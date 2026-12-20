package main

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"math"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

// AWS: the dev machines Handy can spawn and terminate. Everything goes through the aws CLI
// with the credentials from env.zsh (copied out of the private image on every machine), so
// the services don't need them in their environment.

// zshEnv is this process's environment plus env.zsh's exports whose names start with prefix
// (the services don't run zsh, so they lack them). Without env.zsh, your login shell's.
func zshEnv(prefix string) []string {
	env := os.Environ()
	zsh := readFile(filepath.Join(home, ".oh-my-zsh/custom/env.zsh"))
	if zsh == "" {
		for _, kv := range loginEnv() {
			if strings.HasPrefix(kv, prefix) {
				env = append(env, kv)
			}
		}
		return env
	}
	for _, line := range strings.Split(zsh, "\n") {
		kv, ok := strings.CutPrefix(strings.TrimSpace(line), "export "+prefix)
		if k, v, ok2 := strings.Cut(kv, "="); ok && ok2 {
			env = append(env, prefix+k+"="+strings.Trim(v, `"'`))
		}
	}
	return env
}

// loginEnv is the environment an interactive login shell sets up, read once.
var loginEnv = sync.OnceValue(func() []string {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, shell(), "-lic", "env")
	cmd.WaitDelay = time.Second // don't wait on what the rc file left running
	out, err := cmd.Output()
	if err != nil {
		log.Printf("login shell env: %v", err)
	}
	env := []string{}
	for _, line := range strings.Split(string(out), "\n") {
		if k, _, ok := strings.Cut(line, "="); ok && k != "" && !strings.ContainsAny(k, " \t") {
			env = append(env, line)
		}
	}
	return env
})

// aws runs the CLI in a region and decodes its JSON output into out (nil: ignore it).
func aws(region string, out any, args ...string) error {
	cmd := exec.Command("aws", append(args, "--region", region, "--output", "json")...)
	cmd.Env = zshEnv("AWS_")
	b, err := cmd.Output()
	if err != nil {
		var ee *exec.ExitError
		if errors.As(err, &ee) {
			return fmt.Errorf("aws %s: %s", strings.Join(args[:2], " "), strings.TrimSpace(string(ee.Stderr)))
		}
		return err
	}
	if out == nil {
		return nil
	}
	return json.Unmarshal(b, out)
}

var regions struct {
	sync.Mutex
	list []string
}

func awsRegions() ([]string, error) {
	regions.Lock()
	defer regions.Unlock()
	if regions.list == nil {
		var out []string
		if err := aws("us-east-1", &out, "ec2", "describe-regions", "--query", "Regions[].RegionName"); err != nil {
			return nil, err
		}
		slices.Sort(out)
		regions.list = out
	}
	return regions.list, nil
}

func (d *daemon) handleRegions(w http.ResponseWriter, r *http.Request) {
	list, err := awsRegions()
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	writeJSON(w, list)
}

// InstanceType is one choice in the app's new-machine list.
type InstanceType struct {
	Type     string   `json:"type"`
	Category string   `json:"category"` // cpu | gpu
	VCPU     int      `json:"vcpu"`
	Mem      float64  `json:"mem"` // GiB
	GPUs     int      `json:"gpus"`
	GPU      string   `json:"gpu"`    // "NVIDIA L4"
	GPUMem   float64  `json:"gpuMem"` // GiB, per GPU
	Arch     string   `json:"arch"`
	Price    float64  `json:"price"` // USD/hour, on-demand Linux; 0 if unknown
	Zones    []string `json:"-"`     // availability zones that offer it
}

// cpuFamilies: the current general purpose, compute and memory families (m7i, c7a, r8i...).
// GPU types are every NVIDIA one.
var cpuFamilies = regexp.MustCompile(`^[mcr][7-9][ai]$`)

var instanceTypes struct {
	sync.Mutex
	byRegion map[string][]InstanceType
	at       map[string]time.Time
}

// awsInstanceTypes lists the x86_64 types worth offering in a region, with prices, cpu
// first then gpu, cheapest first. Cached for a day.
func awsInstanceTypes(region string) ([]InstanceType, error) {
	instanceTypes.Lock()
	defer instanceTypes.Unlock()
	if instanceTypes.byRegion == nil {
		instanceTypes.byRegion, instanceTypes.at = map[string][]InstanceType{}, map[string]time.Time{}
	}
	if time.Since(instanceTypes.at[region]) < 24*time.Hour {
		return instanceTypes.byRegion[region], nil
	}

	var raw []struct {
		InstanceType string
		VCpuInfo     struct{ DefaultVCpus int }
		MemoryInfo   struct{ SizeInMiB float64 }
		GpuInfo      *struct {
			Gpus []struct {
				Name, Manufacturer string
				Count              int
				MemoryInfo         struct{ SizeInMiB float64 }
			}
		}
	}
	var offers []struct{ InstanceType, Location string }
	var prices map[string]float64
	errs := make(chan error, 3)
	go func() {
		errs <- aws(region, &raw, "ec2", "describe-instance-types", "--filters", "Name=current-generation,Values=true",
			"Name=processor-info.supported-architecture,Values=x86_64", "Name=bare-metal,Values=false", "--query", "InstanceTypes")
	}()
	go func() {
		errs <- aws(region, &offers, "ec2", "describe-instance-type-offerings", "--location-type", "availability-zone",
			"--query", "InstanceTypeOfferings")
	}()
	go func() {
		var err error
		prices, err = awsPrices(region)
		errs <- err
	}()
	for range 3 {
		if err := <-errs; err != nil {
			return nil, err
		}
	}

	zones := map[string][]string{}
	for _, o := range offers {
		zones[o.InstanceType] = append(zones[o.InstanceType], o.Location)
	}
	var list []InstanceType
	for _, t := range raw {
		family, _, _ := strings.Cut(t.InstanceType, ".")
		it := InstanceType{Type: t.InstanceType, Category: "cpu", VCPU: t.VCpuInfo.DefaultVCpus, Mem: t.MemoryInfo.SizeInMiB / 1024,
			Arch: "x86_64", Price: prices[t.InstanceType], Zones: zones[t.InstanceType]}
		if t.GpuInfo != nil && len(t.GpuInfo.Gpus) > 0 {
			g := t.GpuInfo.Gpus[0]
			if g.Manufacturer != "NVIDIA" {
				continue
			}
			it.Category, it.GPUs, it.GPU, it.GPUMem = "gpu", g.Count, "NVIDIA "+g.Name, g.MemoryInfo.SizeInMiB/1024
		} else if !cpuFamilies.MatchString(family) {
			continue
		}
		if len(it.Zones) == 0 {
			continue
		}
		slices.Sort(it.Zones)
		list = append(list, it)
	}
	price := func(t InstanceType) float64 { // unknown prices last
		if t.Price == 0 {
			return math.Inf(1)
		}
		return t.Price
	}
	slices.SortFunc(list, func(a, b InstanceType) int {
		return cmp.Or(strings.Compare(a.Category, b.Category), cmp.Compare(price(a), price(b)), strings.Compare(a.Type, b.Type))
	})
	instanceTypes.byRegion[region], instanceTypes.at[region] = list, time.Now()
	return list, nil
}

// awsPrices is the on-demand Linux price per hour of every instance type in a region, from
// the Pricing API (which lives in us-east-1).
func awsPrices(region string) (map[string]float64, error) {
	var out struct{ PriceList []string }
	err := aws("us-east-1", &out, "pricing", "get-products", "--service-code", "AmazonEC2", "--filters",
		"Type=TERM_MATCH,Field=regionCode,Value="+region,
		"Type=TERM_MATCH,Field=operatingSystem,Value=Linux",
		"Type=TERM_MATCH,Field=tenancy,Value=Shared",
		"Type=TERM_MATCH,Field=preInstalledSw,Value=NA",
		"Type=TERM_MATCH,Field=capacitystatus,Value=Used",
		"Type=TERM_MATCH,Field=operation,Value=RunInstances",
		"Type=TERM_MATCH,Field=licenseModel,Value=No License required")
	if err != nil {
		return nil, err
	}
	prices := map[string]float64{}
	for _, s := range out.PriceList {
		var p struct {
			Product struct{ Attributes struct{ InstanceType string } }
			Terms   struct {
				OnDemand map[string]struct {
					PriceDimensions map[string]struct{ PricePerUnit struct{ USD string } }
				}
			}
		}
		if json.Unmarshal([]byte(s), &p) != nil {
			continue
		}
		for _, term := range p.Terms.OnDemand {
			for _, dim := range term.PriceDimensions {
				if usd, err := strconv.ParseFloat(dim.PricePerUnit.USD, 64); err == nil && usd > 0 {
					prices[p.Product.Attributes.InstanceType] = usd
				}
			}
		}
	}
	return prices, nil
}

func (d *daemon) handleInstanceTypes(w http.ResponseWriter, r *http.Request) {
	region := r.URL.Query().Get("region")
	if list, _ := awsRegions(); !slices.Contains(list, region) {
		http.Error(w, "unknown region", http.StatusBadRequest)
		return
	}
	list, err := awsInstanceTypes(region)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	writeJSON(w, list)
}

// Instance is an EC2 instance that is (or will be) a Handy machine: tagged handy=<name>.
type Instance struct {
	Name     string `json:"name"`
	ID       string `json:"id"`
	Region   string `json:"region"`
	Type     string `json:"type"`
	State    string `json:"state"`
	Launched string `json:"launched"`
	IP       string `json:"-"`
}

var instances struct {
	sync.Mutex
	list []Instance
	at   time.Time
}

// awsInstances finds every handy-tagged instance in every region (cached for 30s; fresh
// forces a new look).
func awsInstances(fresh bool) ([]Instance, error) {
	instances.Lock()
	defer instances.Unlock()
	if !fresh && time.Since(instances.at) < 5*time.Minute {
		return instances.list, nil
	}
	regs, err := awsRegions()
	if err != nil {
		return nil, err
	}
	var mu sync.Mutex
	var wg sync.WaitGroup
	list := []Instance{}
	var firstErr error
	for _, region := range regs {
		wg.Add(1)
		go func() {
			defer wg.Done()
			var out []struct {
				InstanceID      string `json:"InstanceId"`
				InstanceType    string
				LaunchTime      string
				PublicIPAddress string `json:"PublicIpAddress"`
				State           struct{ Name string }
				Tags            []struct{ Key, Value string }
			}
			err := aws(region, &out, "ec2", "describe-instances", "--filters", "Name=tag-key,Values=handy",
				"Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down", "--query", "Reservations[].Instances[]")
			mu.Lock()
			defer mu.Unlock()
			if err != nil {
				firstErr = err
				return
			}
			for _, x := range out {
				in := Instance{ID: x.InstanceID, Region: region, Type: x.InstanceType, State: x.State.Name, Launched: x.LaunchTime, IP: x.PublicIPAddress}
				for _, t := range x.Tags {
					if t.Key == "handy" {
						in.Name = t.Value
					}
				}
				list = append(list, in)
			}
		}()
	}
	wg.Wait()
	if firstErr != nil {
		return nil, firstErr
	}
	slices.SortFunc(list, func(a, b Instance) int { return strings.Compare(a.Name, b.Name) })
	instances.list, instances.at = list, time.Now()
	return list, nil
}

func (d *daemon) handleInstances(w http.ResponseWriter, r *http.Request) {
	list, err := awsInstances(false)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	writeJSON(w, list)
}
