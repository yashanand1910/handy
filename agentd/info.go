package main

import (
	"bufio"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"os/exec"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

// Info is this machine's hardware, for the app's machine details. EC2 is set on an EC2
// instance (from the instance metadata service).
type Info struct {
	CPUs     int     `json:"cpus"`
	CPUModel string  `json:"cpuModel"`
	Mem      float64 `json:"mem"` // GiB
	GPUs     []GPU   `json:"gpus"`
	Disk     float64 `json:"disk"`     // GiB, the filesystem holding ~
	DiskFree float64 `json:"diskFree"` // GiB
	OS       string  `json:"os"`
	Kernel   string  `json:"kernel"`
	Arch     string  `json:"arch"`
	Uptime   int64   `json:"uptime"` // seconds since boot
	IP       string  `json:"ip"`     // its public address, "" if it couldn't be found
	EC2      *EC2    `json:"ec2"`
}

type GPU struct {
	Name string  `json:"name"`
	Mem  float64 `json:"mem"` // GiB
}

type EC2 struct {
	ID       string  `json:"id"`
	Type     string  `json:"type"`
	Region   string  `json:"region"`
	Zone     string  `json:"zone"`
	Price    float64 `json:"price"`    // USD/hour on demand; 0 if unknown
	Launched string  `json:"launched"` // when the instance last started (RFC 3339)
}

var info struct {
	sync.Mutex
	v  *Info
	at time.Time
}

// currentInfo is the machine's info: the hardware read once, the public address (and an EC2
// price that couldn't be found) again every 10 minutes.
func currentInfo() Info {
	info.Lock()
	defer info.Unlock()
	stale := time.Since(info.at) > 10*time.Minute
	if info.v == nil || stale && info.v.EC2 != nil && info.v.EC2.Price == 0 {
		info.v = readInfo()
	} else if stale {
		info.v.IP = publicIP()
	}
	if stale {
		info.at = time.Now()
	}
	return *info.v
}

// GET /info: the hardware (currentInfo); uptime and free disk are live.
func (d *daemon) handleInfo(w http.ResponseWriter, r *http.Request) {
	v := currentInfo()
	var st syscall.Statfs_t
	if syscall.Statfs(home, &st) == nil {
		v.Disk = float64(st.Blocks*uint64(st.Bsize)) / (1 << 30)
		v.DiskFree = float64(st.Bavail*uint64(st.Bsize)) / (1 << 30)
	}
	if up, err := strconv.ParseFloat(strings.Fields(readFile("/proc/uptime") + " 0")[0], 64); err == nil {
		v.Uptime = int64(up)
	}
	writeJSON(w, v)
}

// GET /ping: nothing, fast, for the app's latency.
func (d *daemon) handlePing(w http.ResponseWriter, r *http.Request) {
	w.WriteHeader(http.StatusNoContent)
}

func readInfo() *Info {
	v := &Info{CPUs: runtime.NumCPU(), Arch: runtime.GOARCH, GPUs: []GPU{}}
	for _, line := range strings.Split(readFile("/proc/cpuinfo"), "\n") {
		if k, val, ok := strings.Cut(line, ":"); ok && strings.TrimSpace(k) == "model name" {
			v.CPUModel = strings.Join(strings.Fields(val), " ")
			break
		}
	}
	sc := bufio.NewScanner(strings.NewReader(readFile("/proc/meminfo")))
	for sc.Scan() {
		if f := strings.Fields(sc.Text()); len(f) >= 2 && f[0] == "MemTotal:" {
			kb, _ := strconv.ParseFloat(f[1], 64)
			v.Mem = kb / (1 << 20)
		}
	}
	for _, line := range strings.Split(readFile("/etc/os-release"), "\n") {
		if val, ok := strings.CutPrefix(line, "PRETTY_NAME="); ok {
			v.OS = strings.Trim(val, `"`)
		}
	}
	v.Kernel = strings.TrimSpace(readFile("/proc/sys/kernel/osrelease"))
	if out, err := exec.Command("nvidia-smi", "--query-gpu=name,memory.total", "--format=csv,noheader,nounits").Output(); err == nil {
		for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
			name, mib, ok := strings.Cut(line, ",")
			if !ok {
				continue
			}
			m, _ := strconv.ParseFloat(strings.TrimSpace(mib), 64)
			v.GPUs = append(v.GPUs, GPU{strings.TrimSpace(name), m / 1024})
		}
	}
	v.EC2 = readEC2()
	v.IP = publicIP()
	return v
}

// publicIP is the address this machine reaches the internet from, as AWS's echo service
// sees it (on EC2 that's the instance's public address; at home, the router's).
func publicIP() string {
	resp, err := (&http.Client{Timeout: 3 * time.Second}).Get("https://checkip.amazonaws.com")
	if err != nil {
		return ""
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 64))
	if ip := strings.TrimSpace(string(b)); net.ParseIP(ip) != nil {
		return ip
	}
	return ""
}

// readEC2 asks the instance metadata service (IMDSv2) what instance this is; nil elsewhere.
func readEC2() *EC2 {
	c := &http.Client{Timeout: 500 * time.Millisecond}
	req, _ := http.NewRequest("PUT", "http://169.254.169.254/latest/api/token", nil)
	req.Header.Set("X-aws-ec2-metadata-token-ttl-seconds", "60")
	resp, err := c.Do(req)
	if err != nil {
		return nil
	}
	token, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	get := func(path string) string {
		req, _ := http.NewRequest("GET", "http://169.254.169.254/latest/"+path, nil)
		req.Header.Set("X-aws-ec2-metadata-token", string(token))
		resp, err := c.Do(req)
		if err != nil {
			return ""
		}
		defer resp.Body.Close()
		b, _ := io.ReadAll(resp.Body)
		return string(b)
	}
	var doc struct {
		InstanceID, InstanceType, Region, AvailabilityZone, PendingTime string
	}
	if json.Unmarshal([]byte(get("dynamic/instance-identity/document")), &doc) != nil || doc.InstanceID == "" {
		return nil
	}
	e := &EC2{ID: doc.InstanceID, Type: doc.InstanceType, Region: doc.Region, Zone: doc.AvailabilityZone, Launched: doc.PendingTime}
	// The identity document's pendingTime is the first launch; the instance's own launch time
	// is the last start, which is what's being paid for
	if list, err := awsInstances(false); err == nil {
		for _, x := range list {
			if x.ID == e.ID {
				e.Launched = x.Launched
			}
		}
	}
	if types, err := awsInstanceTypes(e.Region); err == nil {
		for _, t := range types {
			if t.Type == e.Type {
				e.Price = t.Price
			}
		}
	}
	if e.Price == 0 { // not in the offered list (e.g. an older family): ask for it alone
		if prices, err := awsPrices(e.Region); err == nil {
			e.Price = prices[e.Type]
		}
	}
	return e
}
