# Shared Cyrillic character ranges for tracked-file and live tracker text gates.
# Extended-D, U+1E030-U+1E08F, is the UTF-16 surrogate pair D838 + DC30..DC8F.
$script:CyrillicPattern = '[\u0400-\u052F\u1C80-\u1C8F\u1D2B\u1D78\u2DE0-\u2DFF\uA640-\uA69F\uFE2E\uFE2F]|\uD838[\uDC30-\uDC8F]'
