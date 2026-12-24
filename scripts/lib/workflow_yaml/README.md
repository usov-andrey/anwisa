# Workflow YAML parser

The parser modules come from [PyYAML 6.0.3](https://github.com/yaml/pyyaml/tree/6.0.3/lib/yaml) under the included MIT license. Only trailing whitespace was normalized. The local `__init__.py` uses only the reader, tokenizer, parser and node composer. This keeps the check offline with standard Python 3 on the existing runners. No YAML values are constructed as Python objects.
