# Installed contracts for reporting, drift, App tokens and session scratch.
. "$PSScriptRoot\_template-fixtures.ps1"

Invoke-TemplateFixture 'test_transcripts.py' 'both transcript formats through installed status and report'
Invoke-TemplateFixture 'test_process_costs.py' 'explicit process receipts through installed report publication'
Invoke-TemplateFixture 'test_install_drift.py' 'offline installed check.sh drift and controller-pinned role contracts'
Invoke-TemplateFixture 'test_external_profile.py' 'a built-in profile receipt requires an external profile'
Invoke-TemplateFixture 'test_app_token.py' 'implementer App token: scoped mint, env-only delivery, bot identity, watchdog failure'
Invoke-TemplateFixture 'test_session_tmp.py' 'session temp roots: own TMPDIR per agent, removed on exit and kill, watchdog sweep'
Complete-TemplateFixtures
