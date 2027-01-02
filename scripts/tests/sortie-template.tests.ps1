# Render both install profiles and exercise their installed build, reporting and triage routes.
. "$PSScriptRoot\_template-fixtures.ps1"

Invoke-TemplateFixture 'test_template.py' 'rendered install contracts and reporting/triage fixtures'
Invoke-TemplateFixture 'test_set_role.py' 'set-role.py and set-slots.py live switch, drift/render refusals and README contract'
# Real shlock acceptance runs in anwisa-template CI alongside the upstream build fixtures.
if ($env:SORTIE_SHLOCK_BIN) {
    Invoke-TemplateFixture 'test_reaction_triage.py' 'reaction handoff retries and concurrent CI/review use one decision'
}
Complete-TemplateFixtures
