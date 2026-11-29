; Möller–Trumbore ray/triangle test, mirroring FakePGA.IntersectTriangle:
;   P = d x E2, det = E1.P (|det| < 1e-7: parallel, miss), invDet = 1/det,
;   T = o - V0, u = T.P * invDet (miss outside [0,1]),
;   Q = T x E1, v = d.Q * invDet (miss if v < 0 or u + v > 1),
;   t = E2.Q * invDet.
; Like IntersectTriangle, a hit is any t (the caller checks the range).
; Slot fields in: origin, direction, candidate (.x = triangle index).
; Out: on a hit, slot field hit = (t, u, v) and EXIT hit; otherwise EXIT miss.
; (Roadmap step 6 turns this kernel into the Triangle stage program.)

.program triangle
.record  triangle
.queue   hit  0
.queue   miss 1

.alias origin          r0
.alias direction       r1
.alias candidate       r2
.alias P               r3
.alias determinant     r4
.alias inverse         r5
.alias T               r6
.alias u               r7
.alias Q               r8
.alias v               r9
.alias scratch         r10
.alias u_plus_v        r11
.alias t               r12
.alias result          r13

        SLOAD     candidate, candidate
        LOAD      triangle, candidate.x
        SLOAD     origin, origin
        SLOAD     direction, direction

        CROSS     P, direction, @E2, scratch
        DOT       determinant, @E1, P
        ; det > -1e-7 && det < 1e-7: parallel
        FLT       f0, determinant.x, #1e-7
        FLT.and   f0, -determinant.x, #1e-7
        BR        f0, miss

        DIV       inverse, #1, determinant
        SUB       T, origin, @V0
        CROSS     Q, T, @E1, scratch         ; independent of u: issued while the divide runs
        DOT       u, T, P
        MUL       u, u, inverse
        FLT       f1, u.x, #0
        FLT.or    f1, #1, u.x
        BR        f1, miss

        DOT       v, direction, Q
        MUL       v, v, inverse
        ADD       u_plus_v, u, v
        FLT       f2, v.x, #0
        FLT.or    f2, #1, u_plus_v.x
        BR        f2, miss

        DOT       t, @E2, Q
        MUL       t, t, inverse
        MOV       result.x, t.x
        MOV       result.y, u.x
        MOV       result.z, v.x
        SSTORE    hit, result
        EXIT      hit

miss:   EXIT      miss
