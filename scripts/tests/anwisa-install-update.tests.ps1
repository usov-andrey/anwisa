. "$PSScriptRoot\_template-fixtures.ps1"

Invoke-TemplateFixture 'test_install_update.py' 'install self-update from green anwisa main: install, hold, roll back, clone only'
Complete-TemplateFixtures
