package main

import (
	"os/exec"
	"strconv"
	"strings"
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

var (
	loadCache ttl[Load]
	cpuIdle   uint64 // /proc/stat at the last sample
	cpuTotal  uint64
)

// currentLoad is the machine's load, sampled at most every 5 seconds and only while someone
// asks (an open app's stream): CPU is over the span since the last sample.
func currentLoad() Load { return loadCache.get(5*time.Second, readLoad) }

func readLoad() Load {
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
		if t > cpuTotal {
			l.CPU = pct(float64((t-cpuTotal)-(i-cpuIdle)), float64(t-cpuTotal))
		}
		cpuIdle, cpuTotal = i, t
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
	return l
}

// moved reports whether the load differs enough from what the app last got to be worth
// waking its radio for: 3 points anywhere, or a GPU more or less.
func (l Load) moved(from Load) bool {
	far := func(a, b int) bool { return a-b >= 3 || b-a >= 3 }
	if len(l.GPUs) != len(from.GPUs) || far(l.CPU, from.CPU) || far(l.Mem, from.Mem) || far(l.Disk, from.Disk) {
		return true
	}
	for i, g := range l.GPUs {
		if far(g.Util, from.GPUs[i].Util) || far(g.Mem, from.GPUs[i].Mem) {
			return true
		}
	}
	return false
}

func pct(part, whole float64) int {
	if whole <= 0 {
		return 0
	}
	return min(100, max(0, int(part/whole*100+0.5)))
}
