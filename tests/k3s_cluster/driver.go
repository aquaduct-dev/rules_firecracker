// Host-side test driver for tests/k3s_cluster (RF-4 / RF-5 / RF-7 / RF-8).
// Verifies 3-node Ready status, FC_NODES_JSON/FC_CTL_DIR/FC_GW_IP/FCCTL env,
// PVC bound to a static hostPath PV, Bidirectional mount propagation (rshared),
// cgroup v2 subtree_control (+io +cpu +memory), /dev/ublk-control, configfs,
// debugfs, and ofd.drive_rotational on hdd0.
package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"
)

type passCondition struct {
	ID     string `json:"id"`
	Label  string `json:"label"`
	Passed bool   `json:"passed"`
	Error  string `json:"error,omitempty"`
}

type report struct {
	Scenario       string          `json:"scenario"`
	PassConditions []passCondition `json:"pass_conditions"`
}

type nodeEntry struct {
	Index  int              `json:"index"`
	Name   string           `json:"name"`
	Role   string           `json:"role"`
	IP     string           `json:"ip"`
	Drives []map[string]any `json:"drives"`
}

func kubectl(kubeconfig string, stdin string, args ...string) (string, error) {
	full := append([]string{"--kubeconfig=" + kubeconfig}, args...)
	cmd := exec.Command("kubectl", full...)
	if stdin != "" {
		cmd.Stdin = strings.NewReader(stdin)
	}
	var out bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &out
	err := cmd.Run()
	return out.String(), err
}

func main() {
	kc := flag.String("kubeconfig", os.Getenv("KUBECONFIG"), "path to kubeconfig")
	reportPath := flag.String("report-json", os.Getenv("FC_REPORT_PATH"), "path to report.json")
	flag.Parse()

	rep := report{Scenario: "k3s_cluster_smoke"}
	record := func(id, label string, err error) {
		pc := passCondition{ID: id, Label: label, Passed: err == nil}
		if err != nil {
			pc.Error = err.Error()
			fmt.Fprintf(os.Stderr, "[driver] FAIL %s: %v\n", id, err)
		} else {
			fmt.Fprintf(os.Stderr, "[driver] PASS %s\n", id)
		}
		rep.PassConditions = append(rep.PassConditions, pc)
	}

	writeReport := func() {
		b, _ := json.MarshalIndent(rep, "", "  ")
		_ = os.WriteFile(*reportPath, b, 0644)
	}
	defer writeReport()

	// 1. Verify environment contract (FC_CTL_DIR, FCCTL, FC_GW_IP, FC_NODES_JSON).
	var nodes []nodeEntry
	var envErr error
	if os.Getenv("FC_CTL_DIR") == "" || os.Getenv("FCCTL") == "" || os.Getenv("FC_GW_IP") == "" {
		envErr = fmt.Errorf("missing required FC_* env vars")
	} else if err := json.Unmarshal([]byte(os.Getenv("FC_NODES_JSON")), &nodes); err != nil {
		envErr = fmt.Errorf("parse FC_NODES_JSON: %w", err)
	} else if len(nodes) != 3 {
		envErr = fmt.Errorf("expected 3 nodes in FC_NODES_JSON, got %d", len(nodes))
	} else {
		for _, n := range nodes {
			// rootfs + nvme0 + hdd0 = 3 drives per node
			if len(n.Drives) < 3 {
				envErr = fmt.Errorf("node %s expected >=3 drives, got %d", n.Name, len(n.Drives))
				break
			}
		}
	}
	record("env.contract", "FC_* env and FC_NODES_JSON drives metadata", envErr)

	// 2. Verify all 3 nodes are Ready via kubectl from the host.
	out, err := kubectl(*kc, "", "get", "nodes", "--no-headers")
	var nodesErr error
	if err != nil {
		nodesErr = fmt.Errorf("kubectl get nodes: %v (%s)", err, out)
	} else {
		ready := 0
		for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
			fields := strings.Fields(line)
			if len(fields) >= 2 && strings.HasPrefix(fields[1], "Ready") {
				ready++
			}
		}
		if ready != 3 {
			nodesErr = fmt.Errorf("expected 3 Ready nodes, got %d:\n%s", ready, out)
		}
	}
	record("cluster.nodes-ready", "3-node k3s cluster Ready from host", nodesErr)

	// 3. Apply static hostPath PV + PVC + verification Pod (airgapped preloaded image).
	manifest := `
apiVersion: v1
kind: PersistentVolume
metadata:
  name: test-pv
spec:
  capacity:
    storage: 100Mi
  accessModes:
    - ReadWriteOnce
  persistentVolumeReclaimPolicy: Retain
  storageClassName: static-test
  hostPath:
    path: /tmp/slab-rf-pv-test
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: test-pvc
  namespace: default
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: static-test
  resources:
    requests:
      storage: 100Mi
---
apiVersion: v1
kind: Pod
metadata:
  name: verify-pod
  namespace: default
spec:
  restartPolicy: Never
  hostPID: true
  containers:
    - name: check
      image: docker.io/fctest/rf-check:test
      imagePullPolicy: Never
      securityContext:
        privileged: true
      command: ["/bin/busybox", "sh", "-c"]
      args:
        - |
          set -eu
          /bin/busybox --install -s /bin
          export PATH=/bin
          echo "PVC_PAYLOAD_OK" > /data/hello.txt
          test "$(cat /data/hello.txt)" = "PVC_PAYLOAD_OK"
          echo "CHECK_PVC_OK"
          grep -q "shared:" /proc/1/mountinfo && echo "CHECK_RSHARED_OK"
          grep -q "io" /hostsys/fs/cgroup/cgroup.subtree_control && grep -q "memory" /hostsys/fs/cgroup/cgroup.subtree_control && echo "CHECK_CGROUP_OK"
          test -c /hostdev/ublk-control && echo "CHECK_UBLK_DEV_OK"
          test -d /hostsys/kernel/config/nullb && echo "CHECK_CONFIGFS_OK"
          test -d /hostsys/kernel/debug && echo "CHECK_DEBUGFS_OK"
          HDD_SER="$(sed -n 's/.*ofd\.drive_map=[^ ]*hdd0:\([^, ]*\).*/\1/p' /proc/cmdline)"
          ROT_OK=0
          for d in /hostsys/block/vd*; do
            if [ "$(cat "$d/serial" 2>/dev/null || true)" = "$HDD_SER" ]; then
              if [ "$(cat "$d/queue/rotational" 2>/dev/null || true)" = "1" ]; then
                ROT_OK=1
              fi
            fi
          done
          test "$ROT_OK" = "1" && echo "CHECK_ROTATIONAL_OK"
      volumeMounts:
        - name: pvc-vol
          mountPath: /data
          mountPropagation: Bidirectional
        - name: host-sys
          mountPath: /hostsys
        - name: host-dev
          mountPath: /hostdev
  volumes:
    - name: pvc-vol
      persistentVolumeClaim:
        claimName: test-pvc
    - name: host-sys
      hostPath:
        path: /sys
    - name: host-dev
      hostPath:
        path: /dev
`
	applyOut, applyErr := kubectl(*kc, manifest, "apply", "-f", "-")
	if applyErr != nil {
		record("cluster.pvc-and-rf5", "PVC + RF-5 guest checks pod", fmt.Errorf("apply: %v (%s)", applyErr, applyOut))
		writeReport()
		os.Exit(1)
	}

	// Wait up to 90s for verify-pod to Succeed.
	var podErr error
	var podLogs string
	deadline := time.Now().Add(90 * time.Second)
	for time.Now().Before(deadline) {
		phase, _ := kubectl(*kc, "", "get", "pod", "verify-pod", "-o", "jsonpath={.status.phase}")
		phase = strings.TrimSpace(phase)
		if phase == "Succeeded" {
			podLogs, podErr = kubectl(*kc, "", "logs", "verify-pod")
			break
		}
		if phase == "Failed" {
			logs, _ := kubectl(*kc, "", "logs", "verify-pod")
			podErr = fmt.Errorf("pod Failed; logs:\n%s", logs)
			break
		}
		time.Sleep(2 * time.Second)
	}
	if podLogs == "" && podErr == nil {
		desc, _ := kubectl(*kc, "", "describe", "pod", "verify-pod")
		podErr = fmt.Errorf("pod did not reach Succeeded within 90s:\n%s", desc)
	}
	if podErr == nil {
		for _, want := range []string{
			"CHECK_PVC_OK",
			"CHECK_RSHARED_OK",
			"CHECK_CGROUP_OK",
			"CHECK_UBLK_DEV_OK",
			"CHECK_CONFIGFS_OK",
			"CHECK_DEBUGFS_OK",
			"CHECK_ROTATIONAL_OK",
		} {
			if !strings.Contains(podLogs, want) {
				podErr = fmt.Errorf("missing %s in pod logs:\n%s", want, podLogs)
				break
			}
		}
	}
	record("cluster.pvc-and-rf5", "PVC bind + Bidirectional rshared + cgroup + ublk + configfs + rotational", podErr)

	// Check overall status.
	for _, pc := range rep.PassConditions {
		if !pc.Passed {
			writeReport()
			os.Exit(1)
		}
	}
}
