A Haxe project across two packages that writes and reads bytes through
haxe.io: BytesOutput, BytesInput, BytesBuffer and FPHelper, which the
converter reads from its neutral_std (readers and writers over haxe.io.Bytes'
API, Bytes and FPHelper as externs whose Tuck is haxecompat's). The std
modules it reaches are converted beside it (haxe_to_xlang.sh DIR mode).
Translated with `--project` (tuck_project.nim).
