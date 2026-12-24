#!/bin/sh
# Sourced before launching pipeline children, including Sortie and its agents.
# .NET parses this CPU threshold as hex. No machine can meet UINT_MAX CPUs:
# SetProfileRoot becomes a no-op, disabling both playback and recording, without
# moving HOME/XDG caches or touching the owner's shared startup profile.
export DOTNET_MultiCoreJitMinNumCpus=ffffffff
export COMPlus_MultiCoreJitMinNumCpus=ffffffff
