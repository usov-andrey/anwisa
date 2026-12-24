package issuekit_test

// test_template.py copies this file into the pinned Sortie source with the template's patches
// (3.1 label rename, release A; handoff aliases need mac12). It loads the rendered WORKFLOW.md through the engine's own loader and
// checks both label names against the engine's label state model: dispatch, handoff (review),
// terminal, transition and escalation.

import (
	"encoding/json"
	"log/slog"
	"os"
	"slices"
	"strings"
	"testing"

	"github.com/sortie-ai/sortie/internal/config"
	"github.com/sortie-ai/sortie/internal/domain"
	"github.com/sortie-ai/sortie/internal/issuekit"
	"github.com/sortie-ai/sortie/internal/workflow"
)

func TestLabelRenameBridge(t *testing.T) {
	path := os.Getenv("SORTIE_TEMPLATE_WORKFLOW")
	if path == "" {
		t.Skip("template CI renders the workflow")
	}
	var labels struct {
		Labels []map[string]string `json:"labels"`
	}
	raw, err := os.ReadFile(os.Getenv("SORTIE_TEMPLATE_LABEL_MAP"))
	if err == nil {
		err = json.Unmarshal(raw, &labels)
	}
	if err != nil {
		t.Fatalf("label map: %v", err)
	}
	written, other := os.Getenv("SORTIE_TEMPLATE_WRITTEN"), "anwisa"
	if written == "anwisa" {
		other = "legacy"
	}
	names := map[string][2]string{}
	for _, pair := range labels.Labels {
		names[pair["role"]] = [2]string{pair[written], pair[other]}
	}

	t.Setenv("SORTIE_GH_TOKEN", "validation-only")
	wf, err := workflow.Load(path)
	if err != nil {
		t.Fatalf("load rendered workflow: %v", err)
	}
	cfg, err := config.NewServiceConfig(wf.Config)
	if err != nil {
		t.Fatalf("rendered workflow config: %v", err)
	}
	tr := cfg.Tracker
	model := issuekit.NewLabelStateModel(issuekit.NewStateSource(domain.TrackerStates{
		Active: tr.ActiveStates, Terminal: tr.TerminalStates, Handoff: tr.HandoffState,
		HandoffAliases: tr.HandoffAliases,
	}), slog.New(slog.DiscardHandler))
	s := model.Snapshot()
	active, handoff, done, stuck := names["active"], names["handoff"], names["done"], names["stuck"]

	// Dispatch: either active name is a candidate; the written one is listed first.
	for _, name := range active {
		issue := domain.Issue{Identifier: name, State: model.Derive(s, name, []string{name}, false)}
		if got := model.Candidates(s, []domain.Issue{issue}); len(got) != 1 {
			t.Errorf("issue labelled %s is not a dispatch candidate (state %q)", name, issue.State)
		}
	}
	if tr.ActiveStates[0] != active[0] {
		t.Errorf("first active state %q, want written %q", tr.ActiveStates[0], active[0])
	}
	// Exclusion: the server-side filter selects both active names and drops both stuck names.
	filter := tr.QueryFilter
	if !strings.Contains(filter, `label:"`+active[0]+`","`+active[1]+`"`) {
		t.Errorf("query_filter %q does not select both active names", filter)
	}
	for _, name := range stuck {
		if !strings.Contains(filter, `-label:"`+name+`"`) {
			t.Errorf("query_filter %q does not exclude %s", filter, name)
		}
	}
	// Review: the written handoff is the handoff state; either handoff name reads as it,
	// alone or next to either active name, so it never dispatches.
	if tr.HandoffState != handoff[0] {
		t.Errorf("handoff_state %q, want written %q", tr.HandoffState, handoff[0])
	}
	if !slices.Equal(tr.HandoffAliases, []string{handoff[1]}) {
		t.Errorf("handoff_aliases %v, want [%s]", tr.HandoffAliases, handoff[1])
	}
	for _, name := range handoff {
		for _, labels := range [][]string{{name}, {active[0], name}, {active[1], name}} {
			issue := domain.Issue{Identifier: name, State: model.Derive(s, name, labels, false)}
			if issue.State != handoff[0] {
				t.Errorf("issue labelled %v reads %q, want handoff %q", labels, issue.State, handoff[0])
			}
			if got := model.Candidates(s, []domain.Issue{issue}); len(got) != 0 {
				t.Errorf("issue labelled %v dispatches", labels)
			}
		}
	}
	// Terminal: either done name is terminal; a closed issue reads the written one.
	for _, name := range done {
		if state := model.Derive(s, name, []string{name, active[0]}, false); state != name {
			t.Errorf("open issue with %s reads %q, want terminal", name, state)
		}
	}
	if state := model.Derive(s, "closed", nil, true); state != done[0] {
		t.Errorf("closed issue reads %q, want %q", state, done[0])
	}
	// Transitions add the written name and clear the other name of every state.
	plan, err := s.PlanTransition(handoff[0], []string{active[1]}, false)
	if err != nil || plan.Add != handoff[0] || !slices.Equal(plan.Remove, []string{active[1]}) {
		t.Errorf("handoff from %s: %+v, %v", active[1], plan, err)
	}
	plan, err = s.PlanTransition(done[0], []string{active[0], active[1]}, false)
	if err != nil || plan.Add != done[0] || !plan.Close || len(plan.Remove) != 2 {
		t.Errorf("done from both active names: %+v, %v", plan, err)
	}
	// Either handoff name comes off: on done, back to active, and when the handoff is rewritten
	// under its written name.
	for _, name := range handoff {
		for target, labels := range map[string][]string{
			done[0]: {name}, active[0]: {active[0], name}, handoff[0]: {active[0], name},
		} {
			plan, err := s.PlanTransition(target, labels, false)
			if err != nil || (name != target && !slices.Contains(plan.Remove, name)) {
				t.Errorf("%s from %v keeps %s: %+v, %v", target, labels, name, plan, err)
			}
		}
	}
	if plan, err := s.PlanTransition(handoff[0], []string{handoff[1]}, false); err != nil || plan.Add != handoff[0] {
		t.Errorf("handoff from %s does not write %s: %+v, %v", handoff[1], handoff[0], plan, err)
	}
	// Escalation and merge completion write the selected names.
	for kind, reaction := range cfg.Reactions {
		if reaction.Escalation == "label" && reaction.EscalationLabel != stuck[0] {
			t.Errorf("%s escalation_label %q, want %q", kind, reaction.EscalationLabel, stuck[0])
		}
	}
	if target := cfg.Reactions["merge_completion"].Extra["target_state"]; target != done[0] {
		t.Errorf("merge_completion target_state %v, want %q", target, done[0])
	}
}
