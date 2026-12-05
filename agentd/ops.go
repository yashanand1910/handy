package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// Ops: spawning and terminating dev machines from the app. Each op runs as its own process
// (`agentd op <id>`, which outlives agentd restarts) and writes its progress to
// ~/.local/state/agentd/ops/<id>.json; agentd serves that in /state and pushes it to the op's
// Live Activity.

// Op is one spawn or terminate, as the app and the op's Live Activity see it.
type Op struct {
	ID       string   `json:"id"`
	Kind     string   `json:"kind"` // spawn | terminate | update (this machine) | image (./update here)
	Name     string   `json:"name"` // the machine
	Region   string   `json:"region"`
	Type     string   `json:"type"`
	Disk     int      `json:"disk"`
	Status   string   `json:"status"` // running | done | failed
	Steps    []string `json:"steps"`
	Step     int      `json:"step"` // index of the current step; len(Steps) once done
	Detail   string   `json:"detail"`
	Error    string   `json:"error"`
	Started  int64    `json:"started"`
	Ended    int64    `json:"ended"`
	Instance string   `json:"instance"`
	IP       string   `json:"ip"`
	PID      int      `json:"pid"`
	GPU      bool     `json:"gpu"`
}

var (
	opsDir    = filepath.Join(home, ".local/state/agentd/ops")
	validName = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,31}$`)
	sshKey    = filepath.Join(home, ".ssh/master") // the yash-master key pair, on every machine
)

func opPath(id string) string { return filepath.Join(opsDir, id+".json") }

func loadOp(id string) (*Op, error) {
	var op Op
	if err := json.Unmarshal([]byte(readFile(opPath(id))), &op); err != nil {
		return nil, err
	}
	return &op, nil
}

func (op *Op) save() {
	b, _ := json.Marshal(op)
	tmp := opPath(op.ID) + ".tmp"
	if os.WriteFile(tmp, b, 0o600) == nil {
		os.Rename(tmp, opPath(op.ID))
	}
}

// listOps is every op on this machine, newest first. A running op whose process is gone
// (the machine rebooted) is marked failed.
func listOps() []Op {
	files, _ := filepath.Glob(filepath.Join(opsDir, "*.json"))
	ops := []Op{}
	for _, f := range files {
		op, err := loadOp(strings.TrimSuffix(filepath.Base(f), ".json"))
		if err != nil {
			continue
		}
		if op.Status == "running" && syscall.Kill(op.PID, 0) != nil {
			op.Status, op.Error, op.Ended = "failed", "interrupted: the op's process is gone", time.Now().Unix()
			op.save()
		}
		ops = append(ops, *op)
	}
	slices.SortFunc(ops, func(a, b Op) int { return int(b.Started - a.Started) })
	return ops
}

// startOp saves a new op and starts its process.
func startOp(op *Op) error {
	os.MkdirAll(opsDir, 0o700)
	b := make([]byte, 6)
	rand.Read(b)
	op.ID, op.Status, op.Started = hex.EncodeToString(b), "running", time.Now().Unix()
	logf, err := os.Create(filepath.Join(opsDir, op.ID+".log"))
	if err != nil {
		return err
	}
	defer logf.Close()
	op.save()
	bin, _ := os.Executable()
	cmd := exec.Command(bin, "op", op.ID)
	cmd.Stdout, cmd.Stderr = logf, logf
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		os.Remove(opPath(op.ID))
		return err
	}
	go cmd.Wait()
	return nil
}

// busy reports whether a running op already works on this machine name.
func busy(name string) bool {
	return slices.ContainsFunc(listOps(), func(o Op) bool { return o.Name == name && o.Status == "running" })
}

func (d *daemon) handleSpawn(w http.ResponseWriter, r *http.Request) {
	body, ok := decode(r)
	name, region, typ := body["Name"], body["Region"], body["Type"]
	disk, err := strconv.Atoi(body["Disk"])
	switch {
	case !ok || !validName.MatchString(name):
		http.Error(w, "Name: lowercase letters, digits and dashes, up to 32", http.StatusBadRequest)
		return
	case err != nil || disk < 100 || disk > 16384:
		http.Error(w, "Disk: 100 to 16384 GiB", http.StatusBadRequest)
		return
	case busy(name):
		http.Error(w, name+" is already being spawned or terminated", http.StatusBadRequest)
		return
	}
	types, err := awsInstanceTypes(region)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	i := slices.IndexFunc(types, func(t InstanceType) bool { return t.Type == typ })
	if i < 0 {
		http.Error(w, typ+" isn't offered in "+region, http.StatusBadRequest)
		return
	}
	if tunnelExists(name) {
		http.Error(w, "a machine named "+name+" already exists", http.StatusBadRequest)
		return
	}
	if list, err := awsInstances(true); err != nil || slices.ContainsFunc(list, func(x Instance) bool { return x.Name == name }) {
		http.Error(w, "an instance named "+name+" already exists (or AWS can't be reached)", http.StatusBadRequest)
		return
	}
	op := &Op{Kind: "spawn", Name: name, Region: region, Type: typ, Disk: disk, GPU: types[i].Category == "gpu", Steps: spawnSteps}
	if err := startOp(op); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	log.Printf("op %s: spawn %s (%s, %s, %d GiB)", op.ID, name, typ, region, disk)
	writeJSON(w, map[string]string{"id": op.ID})
}

func (d *daemon) handleTerminate(w http.ResponseWriter, r *http.Request) {
	body, _ := decode(r)
	name := body["Name"]
	if name == d.name {
		http.Error(w, "a machine can't terminate itself: ask another one", http.StatusBadRequest)
		return
	}
	if busy(name) {
		http.Error(w, name+" is already being spawned or terminated", http.StatusBadRequest)
		return
	}
	list, err := awsInstances(true)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	i := slices.IndexFunc(list, func(x Instance) bool { return x.Name == name })
	if name == "" || i < 0 {
		http.Error(w, "no instance is tagged handy="+name, http.StatusBadRequest)
		return
	}
	in := list[i]
	op := &Op{Kind: "terminate", Name: name, Region: in.Region, Type: in.Type, Instance: in.ID, IP: in.IP, Steps: terminateSteps}
	if err := startOp(op); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	log.Printf("op %s: terminate %s (%s in %s)", op.ID, name, in.ID, in.Region)
	writeJSON(w, map[string]string{"id": op.ID})
}

func (d *daemon) handleDismiss(w http.ResponseWriter, r *http.Request) {
	body, _ := decode(r)
	op, err := loadOp(filepath.Base(body["ID"]))
	if err != nil || op.Status == "running" {
		http.Error(w, "no finished op "+body["ID"], http.StatusBadRequest)
		return
	}
	os.Remove(opPath(op.ID))
	os.Remove(filepath.Join(opsDir, op.ID+".log"))
}

// OpContent is the op Live Activity's ContentState (Handy's MachineAttributes.ContentState).
type OpContent struct {
	Status  string   `json:"status"`
	Steps   []string `json:"steps"`
	Step    int      `json:"step"`
	Detail  string   `json:"detail"`
	Started int64    `json:"started"`
	Error   string   `json:"error"`
}

// opPushLoop keeps each op's Live Activity (started by the app, which registers its token
// with POST /push Kind=op) current, and ends it when the op finishes.
func (d *daemon) opPushLoop() {
	if d.apns == nil {
		return
	}
	last := map[string]OpContent{}
	for range time.Tick(2 * time.Second) {
		d.mu.Lock()
		tokens := map[string]string{}
		for id, t := range d.push.Ops {
			tokens[id] = t
		}
		d.mu.Unlock()
		if len(tokens) == 0 {
			continue
		}
		ops := map[string]Op{}
		for _, op := range listOps() {
			ops[op.ID] = op
		}
		for id, token := range tokens {
			op, ok := ops[id]
			c := OpContent{op.Status, op.Steps, op.Step, op.Detail, op.Started, op.Error}
			if ok && reflect.DeepEqual(last[id], c) {
				continue
			}
			aps := map[string]any{"timestamp": time.Now().Unix(), "event": "update", "content-state": c}
			finished := !ok || op.Status != "running"
			if finished {
				aps["event"] = "end"
				aps["dismissal-date"] = time.Now().Add(30 * time.Minute).Unix()
				if ok {
					title := map[string]string{"spawn": op.Name + " is ready", "terminate": op.Name + " is terminated",
						"update": op.Name + " is up to date", "image": "Images rebuilt on " + op.Name}[op.Kind]
					if op.Status == "failed" {
						title = op.Kind + " " + op.Name + " failed"
					}
					aps["alert"] = map[string]string{"title": title, "body": op.Error}
				}
			}
			err := d.apns.send(token, map[string]any{"aps": aps}, finished)
			if err != nil && err != errBadToken {
				log.Printf("apns op %s: %v", id, err)
				continue
			}
			last[id] = c
			if finished || err == errBadToken {
				delete(last, id)
				d.mu.Lock()
				delete(d.push.Ops, id)
				d.savePush()
				d.mu.Unlock()
			}
		}
	}
}

func (d *daemon) handleUpdate(w http.ResponseWriter, r *http.Request) {
	body, _ := decode(r)
	kind := body["Kind"]
	op := &Op{Kind: map[string]string{"machine": "update", "image": "image"}[kind], Name: d.name}
	switch {
	case op.Kind == "":
		http.Error(w, "Kind is machine or image", http.StatusBadRequest)
		return
	case busy(d.name):
		http.Error(w, d.name+" is already busy with an op", http.StatusBadRequest)
		return
	case op.Kind == "image":
		op.Steps = imageSteps
	default:
		op.Steps = updateSteps()
	}
	if err := startOp(op); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	log.Printf("op %s: %s update", op.ID, kind)
	writeJSON(w, map[string]string{"id": op.ID})
}

// updateSteps: the root install steps need passwordless sudo and Ubuntu (beam has neither).
func updateSteps() []string {
	steps := []string{"Pull"}
	if strings.Contains(readFile("/etc/os-release"), "ID=ubuntu") && exec.Command("sudo", "-n", "true").Run() == nil {
		steps = append(steps, rootSteps...)
	}
	return append(steps, "zsh", "tmux", "rust", "claude", "link", "agentd")
}

// The steps, as the app shows them. Bootstrap's are install.sh's ("==> <step>"); docker-engine
// and nvidia only run where the image lacks them, so they're added when they show up.
var (
	rootSteps      = []string{"packages", "nvim", "node", "go", "tools", "gh", "k8s", "cloudflared"}
	spawnSteps     = slices.Concat([]string{"Launch", "Boot"}, rootSteps, []string{"zsh", "tmux", "rust", "claude", "link", "agentd", "Online"})
	terminateSteps = []string{"Nuke", "Terminate", "Clean up"}
	imageSteps     = []string{"Commit", "Build dev", "Push dev", "Build dev-private", "Push dev-private"}
)

// runOp is `agentd op <id>`: the op's own process.
func runOp(id string) {
	op, err := loadOp(id)
	if err != nil {
		log.Fatalf("op %s: %v", id, err)
	}
	op.PID = os.Getpid()
	op.save()
	switch op.Kind {
	case "spawn":
		err = op.spawn()
	case "terminate":
		err = op.terminate()
	case "update":
		err = op.update()
	case "image":
		err = op.image()
	}
	op.Ended = time.Now().Unix()
	if err != nil {
		log.Printf("failed: %v", err)
		op.Status, op.Error = "failed", err.Error()
	} else {
		op.Status, op.Step = "done", len(op.Steps)
	}
	op.save()
}

// at moves to a step (by title) with a detail line.
func (op *Op) at(step, detail string) {
	if i := slices.Index(op.Steps, step); i >= 0 {
		op.Step = i
	}
	op.note(detail)
}

func (op *Op) note(detail string) {
	log.Printf("[%s] %s", op.Steps[min(op.Step, len(op.Steps)-1)], detail)
	op.Detail = shorten(detail, 120)
	op.save()
}

func (op *Op) spawn() error {
	op.at("Launch", "Finding the image")
	param := "/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
	if op.GPU {
		param = "/aws/service/deeplearning/ami/x86_64/base-with-single-cuda-ubuntu-24.04/latest/ami-id"
	}
	var ami string
	if err := aws(op.Region, &ami, "ssm", "get-parameter", "--name", param, "--query", "Parameter.Value"); err != nil {
		return err
	}
	var img struct {
		RootDeviceName string
		Size           int
	}
	if err := aws(op.Region, &img, "ec2", "describe-images", "--image-ids", ami,
		"--query", "Images[0].{RootDeviceName: RootDeviceName, Size: BlockDeviceMappings[0].Ebs.VolumeSize}"); err != nil {
		return err
	}
	op.Disk = max(op.Disk, img.Size)

	op.note("Setting up the key pair and security group")
	if err := ensureKey(op.Region); err != nil {
		return err
	}
	sg, subnets, err := ensureNetwork(op.Region, op.Type)
	if err != nil {
		return err
	}

	tags := fmt.Sprintf(`[{"ResourceType":"instance","Tags":[{"Key":"Name","Value":"yash-%[1]s"},{"Key":"handy","Value":"%[1]s"}]},`+
		`{"ResourceType":"volume","Tags":[{"Key":"Name","Value":"yash-%[1]s"},{"Key":"handy","Value":"%[1]s"}]}]`, op.Name)
	disks := fmt.Sprintf(`[{"DeviceName":%q,"Ebs":{"VolumeSize":%d,"VolumeType":"gp3","DeleteOnTermination":true}}]`, img.RootDeviceName, op.Disk)
	for _, subnet := range subnets { // zones run out of capacity: try the next
		op.note("Launching " + op.Type + " in " + subnet.zone)
		nic := fmt.Sprintf(`[{"DeviceIndex":0,"SubnetId":%q,"Groups":[%q],"AssociatePublicIpAddress":true}]`, subnet.id, sg)
		err = aws(op.Region, &op.Instance, "ec2", "run-instances", "--image-id", ami, "--instance-type", op.Type,
			"--key-name", keyName, "--network-interfaces", nic, "--block-device-mappings", disks,
			"--tag-specifications", tags, "--metadata-options", "HttpTokens=required", "--query", "Instances[0].InstanceId")
		if err == nil || !strings.Contains(err.Error(), "InsufficientInstanceCapacity") {
			break
		}
		op.note(subnet.zone + " has no capacity")
	}
	if err != nil {
		return err
	}
	op.save()

	op.at("Boot", "Waiting for "+op.Instance+" to start")
	if err := aws(op.Region, nil, "ec2", "wait", "instance-running", "--instance-ids", op.Instance); err != nil {
		return err
	}
	if err := aws(op.Region, &op.IP, "ec2", "describe-instances", "--instance-ids", op.Instance,
		"--query", "Reservations[0].Instances[0].PublicIpAddress"); err != nil {
		return err
	}
	op.note("Waiting for SSH on " + op.IP)
	deadline := time.Now().Add(10 * time.Minute)
	for ssh(op.IP, "true").Run() != nil {
		if time.Now().After(deadline) {
			return fmt.Errorf("no SSH on %s after 10 minutes", op.IP)
		}
		time.Sleep(5 * time.Second)
	}
	op.note("Waiting for cloud-init")
	ssh(op.IP, "cloud-init status --wait").Run()
	// The image's own apt runs at boot (unattended upgrades): wait for its lock, don't fail
	if out, err := ssh(op.IP, `echo 'DPkg::Lock::Timeout "900";' | sudo tee /etc/apt/apt.conf.d/90handy-lock >/dev/null`).CombinedOutput(); err != nil {
		return fmt.Errorf("apt lock timeout: %v: %s", err, out)
	}

	// The private image needs a docker login: hand over ours (nuke removes it)
	cmd := ssh(op.IP, "sudo install -d -m 700 /root/.docker && sudo tee /root/.docker/config.json >/dev/null")
	creds, err := os.Open(filepath.Join(home, ".docker/config.json"))
	if err != nil {
		return err
	}
	defer creds.Close()
	cmd.Stdin = creds
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("docker login: %v: %s", err, out)
	}

	// Handy's secrets from this machine, not the image (which may predate them): bootstrap's
	// copy only overwrites what the image has
	op.note("Copying Handy's token, APNs key and Cloudflare login")
	if err := sendFiles(op.IP, ".config/agentd/token", ".config/agentd/apns.p8", ".config/agentd/apns.env", ".cloudflared/cert.pem"); err != nil {
		return err
	}

	op.at("packages", "Bootstrapping")
	err = op.stream(ssh(op.IP, "curl -fsSL https://raw.githubusercontent.com/yashanand1910/dotfiles/stable/scripts/bootstrap -o /tmp/bootstrap && bash /tmp/bootstrap "+op.Name), op.installLine)
	if err != nil {
		return fmt.Errorf("bootstrap: %v (last: %s)", err, op.Detail)
	}
	// This machine's env.zsh is newer than the image's (e.g. the Claude Code login token)
	if err := sendFiles(op.IP, ".oh-my-zsh/custom/env.zsh"); err != nil {
		return err
	}
	// The token's account, so the app counts the new machine's limits as this account's
	if a := claudeAccount(); a.UUID != "" {
		b, _ := json.Marshal(a)
		cmd := ssh(op.IP, "install -d -m 700 ~/.config/agentd && umask 077 && cat > ~/.config/agentd/account.json")
		cmd.Stdin = strings.NewReader(string(b))
		if out, err := cmd.CombinedOutput(); err != nil {
			return fmt.Errorf("copying the account: %v: %s", err, out)
		}
	}

	op.at("Online", "Waiting for handy-"+op.Name+" to answer")
	deadline = time.Now().Add(5 * time.Minute)
	for !answers(op.Name) {
		if time.Now().After(deadline) {
			return fmt.Errorf("handy-%s didn't come online in 5 minutes", op.Name)
		}
		time.Sleep(5 * time.Second)
	}
	op.note(op.Name + " is ready")
	return nil
}

// installLine follows install.sh's output: "==> <step>" starts a step (added if unexpected).
func (op *Op) installLine(line string) {
	if step, ok := strings.CutPrefix(line, "==> "); ok {
		if !slices.Contains(op.Steps, step) {
			op.Steps = slices.Insert(op.Steps, op.Step+1, step)
		}
		op.at(step, line)
	} else {
		op.note(line)
	}
}

// update brings this machine up to date: the latest dotfiles, its tools (the steps bootstrap
// ran, minus copying credentials, which would overwrite newer local ones), and agentd, which
// restarts last (this process outlives that).
func (op *Op) update() error {
	dotfiles := filepath.Join(home, "code/dotfiles")
	op.at("Pull", "git pull")
	if err := op.stream(exec.Command("git", "-C", dotfiles, "pull", "--ff-only"), op.note); err != nil {
		return fmt.Errorf("git pull: %v (%s)", err, op.Detail)
	}
	install := filepath.Join(dotfiles, "scripts/install.sh")
	var root, user []string
	for _, s := range op.Steps[1:] {
		if slices.Contains(rootSteps, s) {
			root = append(root, s)
		} else {
			user = append(user, s)
		}
	}
	if len(root) > 0 {
		if err := op.stream(exec.Command("sudo", append([]string{"-n", install}, root...)...), op.installLine); err != nil {
			return fmt.Errorf("install: %v (%s)", err, op.Detail)
		}
	}
	cmd := exec.Command(install, user...)
	cmd.Env = append(os.Environ(), "DOTFILES="+dotfiles, "AGENTD_NAME="+op.Name)
	if err := op.stream(cmd, op.installLine); err != nil {
		return fmt.Errorf("install: %v (%s)", err, op.Detail)
	}
	op.note(op.Name + " is up to date")
	return nil
}

// image runs ./update: commits and pushes this machine's config, then rebuilds and pushes the
// dev and dev-private images that new machines are bootstrapped from.
func (op *Op) image() error {
	cmd := exec.Command("zsh", "-c", "source ~/.oh-my-zsh/custom/env.zsh && ./update")
	cmd.Dir = filepath.Join(home, "code/dotfiles")
	op.at("Commit", "git pull, commit and push")
	err := op.stream(cmd, func(line string) {
		switch {
		case strings.HasPrefix(line, "+ docker buildx build") && strings.Contains(line, "dev-private"):
			op.at("Build dev-private", line)
		case strings.HasPrefix(line, "+ docker buildx build"):
			op.at("Build dev", line)
		case strings.HasPrefix(line, "+ docker push yashanand1910/dev-private"):
			op.at("Push dev-private", line)
		case strings.HasPrefix(line, "+ docker push"):
			op.at("Push dev", line)
		default:
			op.note(line)
		}
	})
	if err != nil {
		return fmt.Errorf("./update: %v (%s)", err, op.Detail)
	}
	op.note("Images pushed")
	return nil
}

func (op *Op) terminate() error {
	op.at("Nuke", "Connecting to "+op.IP)
	if op.IP != "" && ssh(op.IP, "true").Run() == nil {
		err := op.stream(ssh(op.IP, "f=~/code/dotfiles/scripts/nuke; if [ -x $f ]; then $f --yes; else echo 'already nuked'; fi"), op.note)
		if err != nil {
			op.note(fmt.Sprintf("nuke exited with %v; terminating anyway", err))
		}
	} else {
		op.note("Not reachable over SSH: skipping nuke")
	}

	op.at("Terminate", "Terminating "+op.Instance)
	if err := aws(op.Region, nil, "ec2", "terminate-instances", "--instance-ids", op.Instance); err != nil {
		return err
	}
	op.note("Waiting for " + op.Instance + " to terminate")
	if err := aws(op.Region, nil, "ec2", "wait", "instance-terminated", "--instance-ids", op.Instance); err != nil {
		return err
	}

	op.at("Clean up", "Removing the tunnel")
	if tunnelExists(op.Name) { // nuke deletes it; not when the machine was unreachable
		exec.Command("cloudflared", "tunnel", "cleanup", "handy-"+op.Name).Run()
		if out, err := exec.Command("cloudflared", "tunnel", "delete", "-f", "handy-"+op.Name).CombinedOutput(); err != nil {
			return fmt.Errorf("tunnel delete: %v: %s", err, out)
		}
	}
	op.note("Removing handy-" + op.Name + ".yashanand.dev")
	if err := deleteDNS("handy-" + op.Name + ".yashanand.dev"); err != nil {
		return fmt.Errorf("DNS record: %v", err)
	}
	op.note(op.Name + " is gone")
	return nil
}

// stream runs cmd, handing each output line to each (ANSI codes and \r progress stripped).
func (op *Op) stream(cmd *exec.Cmd, each func(string)) error {
	pr, pw, err := os.Pipe()
	if err != nil {
		return err
	}
	cmd.Stdout, cmd.Stderr = pw, pw
	if err := cmd.Start(); err != nil {
		pw.Close()
		pr.Close()
		return err
	}
	pw.Close()
	sc := bufio.NewScanner(pr)
	sc.Buffer(make([]byte, 64<<10), 1<<20)
	for sc.Scan() {
		line := sc.Text()
		if i := strings.LastIndex(line, "\r"); i >= 0 {
			line = line[i+1:]
		}
		line = strings.TrimSpace(ansi.ReplaceAllString(line, ""))
		if line != "" {
			each(line)
		}
	}
	pr.Close()
	return cmd.Wait()
}

var ansi = regexp.MustCompile(`\x1b\[[0-9;?]*[a-zA-Z]`)

// ssh runs a command on a new machine as ubuntu, with the shared key. Host keys aren't
// pinned: the machines are new each time.
func ssh(ip, command string) *exec.Cmd {
	return exec.Command("ssh", "-i", sshKey, "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no",
		"-o", "UserKnownHostsFile=/dev/null", "-o", "LogLevel=ERROR", "-o", "ConnectTimeout=10",
		"-o", "ServerAliveInterval=30", "ubuntu@"+ip, command)
}

// sendFiles copies files under ~ to the same paths on a machine, private (0600 in 0700 dirs).
func sendFiles(ip string, paths ...string) error {
	for _, p := range paths {
		f, err := os.Open(filepath.Join(home, p))
		if os.IsNotExist(err) {
			continue
		} else if err != nil {
			return err
		}
		cmd := ssh(ip, fmt.Sprintf("install -d -m 700 ~/%s && umask 077 && cat > ~/%s", filepath.Dir(p), p))
		cmd.Stdin = f
		out, err := cmd.CombinedOutput()
		f.Close()
		if err != nil {
			return fmt.Errorf("copying %s: %v: %s", p, err, out)
		}
	}
	return nil
}

// deleteDNS removes a tunnel's DNS record, which deleting the tunnel leaves behind. It uses
// the API token inside cloudflared's login (~/.cloudflared/cert.pem), scoped to the zone.
func deleteDNS(host string) error {
	pem := readFile(filepath.Join(home, ".cloudflared/cert.pem"))
	_, b, _ := strings.Cut(pem, "-----BEGIN ARGO TUNNEL TOKEN-----")
	b, _, _ = strings.Cut(b, "-----END")
	raw, err := base64.StdEncoding.DecodeString(strings.Join(strings.Fields(b), ""))
	if err != nil {
		return fmt.Errorf("cert.pem: %v", err)
	}
	var t struct{ ZoneID, APIToken string }
	if err := json.Unmarshal(raw, &t); err != nil {
		return fmt.Errorf("cert.pem: %v", err)
	}
	call := func(method, path string) (ids []string, err error) {
		req, _ := http.NewRequest(method, "https://api.cloudflare.com/client/v4/zones/"+t.ZoneID+"/dns_records"+path, nil)
		req.Header.Set("Authorization", "Bearer "+t.APIToken)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			return nil, err
		}
		defer resp.Body.Close()
		var r struct {
			Success bool
			Errors  []struct{ Message string }
			Result  json.RawMessage
		}
		if err := json.NewDecoder(resp.Body).Decode(&r); err != nil {
			return nil, err
		}
		if !r.Success {
			return nil, fmt.Errorf("%s %s: %v", method, path, r.Errors)
		}
		var list []struct{ ID string }
		json.Unmarshal(r.Result, &list)
		for _, x := range list {
			ids = append(ids, x.ID)
		}
		return ids, nil
	}
	ids, err := call("GET", "?name="+host)
	for _, id := range ids {
		if err == nil {
			_, err = call("DELETE", "/"+id)
		}
	}
	return err
}

func tunnelExists(name string) bool {
	out, _ := exec.Command("cloudflared", "tunnel", "list", "--name", "handy-"+name, "--output", "json").Output()
	var list []any
	return json.Unmarshal(out, &list) == nil && len(list) > 0
}

// publicDNSClient resolves through Cloudflare's DNS: this machine's resolver may still cache
// "no such host" from before the tunnel's record existed (for the zone's 30 minutes).
var publicDNSClient = &http.Client{Timeout: 10 * time.Second, Transport: &http.Transport{
	DialContext: (&net.Dialer{Timeout: 10 * time.Second, Resolver: &net.Resolver{PreferGo: true,
		Dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, network, "1.1.1.1:53")
		}}}).DialContext,
}}

// answers reports whether the machine's agentd is reachable through its tunnel.
func answers(name string) bool {
	req, _ := http.NewRequest("GET", "https://handy-"+name+".yashanand.dev/state", nil)
	req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(readFile(filepath.Join(confDir, "token"))))
	resp, err := publicDNSClient.Do(req)
	if err != nil {
		return false
	}
	resp.Body.Close()
	return resp.StatusCode == http.StatusOK
}

// keyName is the key pair new machines get: ~/.ssh/master.pub, imported where it's missing.
const keyName = "yash-master"

func ensureKey(region string) error {
	var names []string
	if err := aws(region, &names, "ec2", "describe-key-pairs", "--filters", "Name=key-name,Values="+keyName, "--query", "KeyPairs[].KeyName"); err != nil {
		return err
	}
	if len(names) > 0 {
		return nil
	}
	return aws(region, nil, "ec2", "import-key-pair", "--key-name", keyName, "--public-key-material", "fileb://"+sshKey+".pub")
}

type subnet struct{ id, zone string }

// ensureNetwork returns the security group handy-ssh (SSH only, created where missing) and the
// default VPC's subnets in the zones that offer the instance type.
func ensureNetwork(region, typ string) (string, []subnet, error) {
	var vpc string
	if err := aws(region, &vpc, "ec2", "describe-vpcs", "--filters", "Name=isDefault,Values=true", "--query", "Vpcs[0].VpcId"); err != nil {
		return "", nil, err
	}
	if vpc == "" {
		return "", nil, fmt.Errorf("%s has no default VPC", region)
	}
	var sgs []string
	if err := aws(region, &sgs, "ec2", "describe-security-groups", "--filters", "Name=vpc-id,Values="+vpc,
		"Name=group-name,Values=handy-ssh", "--query", "SecurityGroups[].GroupId"); err != nil {
		return "", nil, err
	}
	var sg string
	if len(sgs) > 0 {
		sg = sgs[0]
	} else {
		if err := aws(region, &sg, "ec2", "create-security-group", "--group-name", "handy-ssh", "--vpc-id", vpc,
			"--description", "Handy dev machines: SSH", "--query", "GroupId"); err != nil {
			return "", nil, err
		}
		if err := aws(region, nil, "ec2", "authorize-security-group-ingress", "--group-id", sg,
			"--protocol", "tcp", "--port", "22", "--cidr", "0.0.0.0/0"); err != nil {
			return "", nil, err
		}
	}
	types, err := awsInstanceTypes(region)
	if err != nil {
		return "", nil, err
	}
	var zones []string
	if i := slices.IndexFunc(types, func(t InstanceType) bool { return t.Type == typ }); i >= 0 {
		zones = types[i].Zones
	}
	var raw []struct{ ID, Zone string }
	if err := aws(region, &raw, "ec2", "describe-subnets", "--filters", "Name=vpc-id,Values="+vpc, "Name=default-for-az,Values=true",
		"--query", "Subnets[].{ID: SubnetId, Zone: AvailabilityZone}"); err != nil {
		return "", nil, err
	}
	var out []subnet
	for _, s := range raw {
		if slices.Contains(zones, s.Zone) {
			out = append(out, subnet{s.ID, s.Zone})
		}
	}
	if len(out) == 0 {
		return "", nil, fmt.Errorf("no default subnet in %s offers %s", region, typ)
	}
	return sg, out, nil
}
