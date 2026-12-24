# Stand-in for `gh`: writes a Cyrillic PR body as raw UTF-8 bytes, as the real gh does.
$bytes = [System.Text.Encoding]::UTF8.GetBytes("## " + (-join ([char[]](0x421, 0x43e, 0x441, 0x435, 0x434, 0x43d, 0x438, 0x435, 0x20, 0x441, 0x43b, 0x443, 0x447, 0x430, 0x438))))
$stdout = [Console]::OpenStandardOutput()
$stdout.Write($bytes, 0, $bytes.Length)
$stdout.Flush()
exit 0
