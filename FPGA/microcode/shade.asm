; Shade stage (roadmap step 7): one bounce of path_tracer after a closest-hit
; traversal (from Box's closest_done), mirroring bounce_ray step for step:
;   accumulated += ray_color * emission;  ray_color *= diffuse
;   position       = o + t d
;   face normal    = normalize(E1 x E2)
;   shading_normal = normalize((1-u-v) N1 + u N2 + v N3)
;   next origin    = position + face normal * 1e-4
;   next direction = perturb(d - 2 (d.n) n, cos of smoothness' largest angle)
; Then path_tracer's choices: with lights and a non-zero ray_color, EXIT shadow
; (Shadow's setup entry); otherwise the next bounce: bounce + 1, and if that was
; the last bounce or ray_color is zero EXIT done, else trace the next ray (EXIT trace).
; A miss (hit_triangle = -1) applies material 0 (the sky) for this and every
; remaining bounce without tracing again, as the old path does, then EXIT done.
; Slot fields in: hit_triangle, closest, origin, direction, ray_color,
; accumulated, path. Out: those, plus shading_normal and bounce_direction.

.program shade
.queue   trace   0
.queue   shadow  1
.queue   done    2

.alias hit          r0
.alias color        r1
.alias accumulated  r2
.alias path         r3
.alias origin       r4
.alias direction    r5
.alias closest      r6
.alias position     r7
.alias normal       r8      ; perturb.inc input
.alias limit        r9      ; perturb.inc input
.alias face         r10
.alias scratch      r11
.alias weighted     r12
.alias shading      r13
.alias material     r14
.alias perturbed    r15     ; perturb.inc output

.entry hit
        SLOAD     hit, hit_triangle
        SLOAD     color, ray_color
        SLOAD     accumulated, accumulated
        SLOAD     path, path
        IEQ       f0, hit.x, #int(-1)
        BR        f0, miss

        SLOAD     origin, origin
        SLOAD     direction, direction
        SLOAD     closest, closest
.record triangle
        LOAD      triangle, hit.x
        MUL       position, direction, closest.x
        ADD       position, position, origin                ; o + t d
        CROSS     normal, @E1, @E2, limit
        NORMALIZE face, normal, limit                        ; face normal
        SUB       scratch.x, #1, closest.y
        SUB       scratch.x, scratch.x, closest.z            ; 1 - u - v
        MUL       weighted, @N1, scratch.x
        MUL       shading, @N2, closest.y
        ADD       weighted, shading, weighted
        MUL       shading, @N3, closest.z
        ADD       weighted, shading, weighted
        NORMALIZE shading, weighted, scratch                 ; shading normal
        MOV       material.x, @material_id

        MUL       weighted, face, #1e-4
        ADD       origin, weighted, position                 ; next origin
        SSTORE    origin, origin
        SSTORE    shading_normal, shading
        DOT       weighted, direction, shading
        MUL       weighted, weighted, #-2
        MUL       scratch, shading, weighted.x
        ADD       normal, scratch, direction                 ; reflected: d - 2 (d.n) n

.record material
        LOAD      material, material.x
        MUL       scratch, color, @emission
        ADD       accumulated, scratch, accumulated
        MUL       color, color, @diffuse
        MOV       scratch.x, @smoothness
.record smoothness
        LOAD      smoothness, scratch.x
        MOV       limit.x, @cosine

.include "perturb.inc"

        SSTORE    bounce_direction, perturbed
        SSTORE    ray_color, color
        SSTORE    accumulated, accumulated
        ; A shadow ray when there are lights and ray_color is not zero
        IEQ       f1, $light_count.x, #int(0)
        VZERO     f2, color
        BR        f1, next_bounce
        BR        f2, next_bounce
        EXIT      shadow

next_bounce:
        IADD      path.x, path.x, #1
        SSTORE    path, path
        IEQ       f3, path.x, $bounce_count.x
        BR        f3, finish
        VZERO     f2, color
        BR        f2, finish
        SSTORE    direction, perturbed
        SSTORE    trace, #(0, 1e10, 0)                       ; closest hit up to 1e10
        EXIT      trace
finish: EXIT      done

        ; Miss: material 0 for this and every remaining bounce
.record material
miss:   LOAD      material, #int(0)
miss_bounce:
        MUL       scratch, color, @emission
        ADD       accumulated, scratch, accumulated
        MUL       color, color, @diffuse
        IADD      path.x, path.x, #1
        IEQ       f3, path.x, $bounce_count.x
        BR        f3, miss_done
        VZERO     f2, color
        BRN       f2, miss_bounce
miss_done:
        SSTORE    accumulated, accumulated
        SSTORE    ray_color, color
        SSTORE    path, path
        EXIT      done
