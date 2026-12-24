package orchestrator

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"testing"
	"time"

	"github.com/sortie-ai/sortie/internal/domain"
)

// Real auto_merge reaction before and after the rendered watchdog command. GitHub
// and the upstream reaction store use fixtures; the watchdog, journal and merge loop are real.
func TestWatchdogCancelledRequiredRunThenMerge(t *testing.T) {
	read := func() map[string]interface{} {
		t.Helper()
		data, err := os.ReadFile(os.Getenv("RECOVERY_API"))
		if err != nil {
			t.Fatal(err)
		}
		var api map[string]interface{}
		if err := json.Unmarshal(data, &api); err != nil {
			t.Fatal(err)
		}
		return api
	}
	state := stateWithAutoMergePending(t, "3737", 1215)
	metrics := newAutoMergeMetricsSpy()
	merged := 0
	scm := &controlledSCMAdapter{
		getMergeabilityFn: func(_ context.Context, _ int, _, _ string) (domain.PRMergeStatus, error) {
			status := domain.MergeabilityBlocked
			if read()["pr"].(map[string]interface{})["mergeStateStatus"] == "CLEAN" {
				status = domain.MergeabilityClean
			}
			return domain.PRMergeStatus{Mergeability: status, HeadSHA: "c891178"}, nil
		},
		mergePRFn: func(_ context.Context, _ int, _, _ string, _ domain.MergeStrategy, _, _, head string) (domain.MergeResult, error) {
			if head != "c891178" {
				t.Fatalf("merge head = %s", head)
			}
			merged++
			return domain.MergeResult{SHA: "merged-sha", Merged: true}, nil
		},
	}
	params := autoMergeParams(&reviewReconcileStore{}, scm, &reviewTrackerStub{})
	tick := func() {
		reconcileAutoMerge(state, params, discardLogger(), context.Background(), metrics)
		state.TrackerOpsWg.Wait()
	}
	tick()
	if merged != 0 {
		t.Fatal("merged while protection was BLOCKED")
	}
	for i := 0; i < 2; i++ {
		cmd := exec.Command("bash", "-e", "-c", os.Getenv("RECOVERY_COMMAND"))
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("watchdog: %v %s", err, out)
		}
	}
	api := read()
	if api["reruns"].(float64) != 1 {
		t.Fatalf("reruns = %v, want one", api["reruns"])
	}
	// GitHub completes the one submitted rerun; protection now becomes CLEAN.
	api["pr"].(map[string]interface{})["mergeStateStatus"] = "CLEAN"
	data, err := json.Marshal(api)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(os.Getenv("RECOVERY_API"), data, 0600); err != nil {
		t.Fatal(err)
	}
	params.NowFunc = func() time.Time { return autoMergeBaseTime.Add(10 * time.Minute) }
	tick()
	if merged != 1 || metrics.autoMerge["merged"] != 1 {
		t.Fatalf("merges = %d, metrics = %v", merged, metrics.autoMerge)
	}
	if len(state.PendingReactions) != 0 {
		t.Fatal("auto_merge still pending after merge")
	}
}
