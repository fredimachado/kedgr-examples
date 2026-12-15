package main

import (
	"os"
	"os/exec"
	"strings"
	"testing"
)

func TestServeRefusesAShortToken(t *testing.T) {
	if os.Getenv("OPS_ALERTS_TEST_COMMAND") == "1" {
		os.Args = []string{"ops-alerts", "serve"}
		main()
		return
	}
	for _, token := range []string{"", "too-short"} {
		cmd := exec.Command(os.Args[0], "-test.run=^TestServeRefusesAShortToken$")
		for _, value := range os.Environ() {
			key := strings.SplitN(value, "=", 2)[0]
			if !strings.EqualFold(key, "HOOK_TOKEN") && !strings.EqualFold(key, "OPS_ALERTS_TEST_COMMAND") {
				cmd.Env = append(cmd.Env, value)
			}
		}
		cmd.Env = append(cmd.Env, "OPS_ALERTS_TEST_COMMAND=1", "HOOK_TOKEN="+token)
		out, err := cmd.CombinedOutput()
		if err == nil || !strings.Contains(string(out), "HOOK_TOKEN") {
			t.Fatalf("token %q: error=%v output=%s", token, err, out)
		}
	}
}
