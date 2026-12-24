# Exercise release B through production CLIs and a release A installed updater.
. "$PSScriptRoot\_template-fixtures.ps1"
Invoke-TemplateFixture 'test_cutover.py' 'path cutover: renders, selection, channel provenance and A-installed upgrade/rollback'
Complete-TemplateFixtures
