; Triangle stage (roadmap step 6): one leaf test of a BVH traversal.
; Möller–Trumbore, mirroring FakePGA.IntersectTriangle:
;   P = d x E2, det = E1.P (|det| < 1e-7: parallel, miss), invDet = 1/det,
;   T = o - V0, u = T.P * invDet (miss outside [0,1]),
;   Q = T x E1, v = d.Q * invDet (miss if v < 0 or u + v > 1),
;   t = E2.Q * invDet.
; Then the range check of BVH.ClosestHit / BVH.Occluded: a hit counts when
; 1e-7 < t < limit, where the limit is closest.t (closest hit) or max_distance
; (any hit).
; Slot fields in: origin, direction, trace (.x mode, .y max_distance),
; candidate (.x triangle index), closest.
; Out: closest hit: on a hit, closest = (t, u, v) and hit_triangle = candidate;
;      then EXIT continue (back to Box's continue entry).
;      any hit: a hit exits occluded (traversal done); otherwise EXIT continue.

.program triangle
.record  triangle
.queue   continue 0
.queue   occluded 1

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
.alias trace           r14
.alias limit           r15

.entry start
        SLOAD     candidate, candidate
        LOAD      triangle, candidate.x
        SLOAD     origin, origin
        SLOAD     direction, direction
        SLOAD     trace, trace
        SLOAD     limit, closest

        CROSS     P, direction, @E2, scratch
        DOT       determinant, @E1, P
        ; det > -1e-7 && det < 1e-7: parallel
        FLT       f0, determinant.x, #1e-7
        FLT.and   f0, -determinant.x, #1e-7
        BR        f0, done

        DIV       inverse, #1, determinant
        SUB       T, origin, @V0
        CROSS     Q, T, @E1, scratch         ; independent of u: issued while the divide runs
        DOT       u, T, P
        MUL       u, u, inverse
        FLT       f1, u.x, #0
        FLT.or    f1, #1, u.x
        BR        f1, done

        DOT       v, direction, Q
        MUL       v, v, inverse
        ADD       u_plus_v, u, v
        FLT       f2, v.x, #0
        FLT.or    f2, #1, u_plus_v.x
        BR        f2, done

        DOT       t, @E2, Q
        MUL       t, t, inverse

        ; Range: 1e-7 < t < limit (closest.t, or max_distance for any hit)
        IEQ       f3, trace.x, #int(1)        ; any-hit mode
        SEL       limit.x, f3, trace.y, limit.x
        FLT       f4, #1e-7, t.x
        FLT.and   f4, t.x, limit.x
        BRN       f4, done
        BR        f3, occluded

        MOV       result.x, t.x
        MOV       result.y, u.x
        MOV       result.z, v.x
        SSTORE    closest, result
        SSTORE    hit_triangle, candidate
done:   EXIT      continue

occluded:
        EXIT      occluded
