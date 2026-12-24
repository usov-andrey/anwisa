# Example consumer

An example receipt for a project that runs Anwisa's Sortie template
([`scripts/anwisa/mac`](../../scripts/anwisa/mac/README.md)). The values are
placeholders; nothing here names a real repository.

[render-inputs.json](render-inputs.json) is a receipt for a generic installation.
Supply an external host profile with `--profile-dir PATH`, or add absolute
profile directories to `profile_dirs` in a receipt. The
[profile contract](../../scripts/anwisa/mac/README.md#profiles) describes its files
and hook points.

Render to a new directory with this command:

```sh
python3 scripts/anwisa/mac/render.py --repo example-org/example-app \
  --dir /Users/user/sortie-example-app --name example-app --slots 1 \
  --repository-inputs examples/consumer/repository-inputs \
  --trusted-author example-owner --trusted-author example-reviewer \
  --reviewer-login example-reviewer --time-zone UTC --output /Users/user/sortie-example-app
```

For receipt-based rendering, set `repository_inputs` to the absolute path of the
example input directory.

CI replays the receipt and validates the rendered workflow
(`scripts/anwisa/ci.py validate`, workflow `anwisa-template`).
