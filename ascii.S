// size_t ascii_run(const char *bytes, size_t length)
// Stop at C0, DEL or non-ASCII. Never load across the end of a PTY read.
.text
.p2align 4
.globl _ascii_run
_ascii_run:
    mov x2, #0
    cmp x1, #16
    b.lo Ltail
    movi v0.16b, #32
    movi v1.16b, #94
Lvector:
    ldr q2, [x0, x2]
    sub v2.16b, v2.16b, v0.16b
    cmhi v2.16b, v2.16b, v1.16b
    shrn v2.8b, v2.8h, #4
    fmov x3, d2
    cbnz x3, Lmatch
    add x2, x2, #16
    sub x1, x1, #16
    cmp x1, #16
    b.hs Lvector
Ltail:
    cbz x1, Ldone
    ldrb w3, [x0, x2]
    sub w3, w3, #32
    cmp w3, #94
    b.hi Ldone
    add x2, x2, #1
    sub x1, x1, #1
    b Ltail
Lmatch:
    // Four bits per byte, little endian.
    rbit x3, x3
    clz x3, x3
    add x2, x2, x3, lsr #2
Ldone:
    mov x0, x2
    ret
