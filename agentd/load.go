package main

import (
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

// Load is how busy this machine is right now, in whole percent, for the app's usage bars.
type Load struct {
	CPU  int       `json:"cpu"`
	Mem  int       `json:"mem"`
	Disk int       `json:"disk"` // the filesystem holding ~
	GPUs []GPULoad `json:"gpus"`
}

type GPULoad struct {
	Util int `json:"util"`
	Mem  int `json:"mem"`
}

var load struct {
	sync.Mutex
	v Load
}

// loadLoop samples the machine's load every 3 seconds (CPU over that span).
func loadLoop() {
	var idle, total uint64
	for {
		var l Load
		if f := strings.Fields(strings.SplitN(readFile("/proc/stat"), "\n", 2)[0]); len(f) > 4 && f[0] == "cpu" {
			var i, t uint64
			for k, s := range f[1:] {
				n, _ := strconv.ParseUint(s, 10, 64)
				t += n
				if k == 3 || k == 4 { // idle, iowait
					i += n
				}
			}
			if t > total {
				l.CPU = pct(float64((t-total)-(i-idle)), float64(t-total))
			}
			idle, total = i, t
		}
		mem := map[string]float64{}
		for _, line := range strings.Split(readFile("/proc/meminfo"), "\n") {
			if f := strings.Fields(line); len(f) >= 2 {
				mem[f[0]], _ = strconv.ParseFloat(f[1], 64)
			}
		}
		l.Mem = pct(mem["MemTotal:"]-mem["MemAvailable:"], mem["MemTotal:"])
		var st syscall.Statfs_t
		if syscall.Statfs(home, &st) == nil {
			l.Disk = pct(float64(st.Blocks-st.Bfree), float64(st.Blocks-st.Bfree+st.Bavail))
		}
		l.GPUs = []GPULoad{}
		if out, err := exec.Command("nvidia-smi", "--query-gpu=utilization.gpu,memory.used,memory.total", "--format=csv,noheader,nounits").Output(); err == nil {
			for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
				f := strings.Split(line, ",")
				if len(f) != 3 {
					continue
				}
				var n [3]float64
				for k := range f {
					n[k], _ = strconv.ParseFloat(strings.TrimSpace(f[k]), 64)
				}
				l.GPUs = append(l.GPUs, GPULoad{int(n[0]), pct(n[1], n[2])})
			}
		}
		load.Lock()
		load.v = l
		load.Unlock()
		time.Sleep(3 * time.Second)
	}
}

func pct(part, whole float64) int {
	if whole <= 0 {
		return 0
	}
	return min(100, max(0, int(part/whole*100+0.5)))
}

func currentLoad() Load {
	load.Lock()
	defer load.Unlock()
	return load.v
}
