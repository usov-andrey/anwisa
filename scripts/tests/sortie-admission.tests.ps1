# Real patched Sortie boundaries and per-install queue admission settings.
. "$PSScriptRoot\_template-fixtures.ps1"
Invoke-TemplateFixture 'test_admission.py' 'Sortie starts only queued work within WIP and reports the same configured WIP'
Complete-TemplateFixtures
