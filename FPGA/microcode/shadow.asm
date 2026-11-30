; Shadow stage (roadmap step 7): path_tracer's shadow ray to a random light, then
; the next bounce.
;   setup (from Shade): light = (r[15:0] * light_count) >> 16 (path_tracer's
;     light_choice); toLight = V0 - origin; distance = sqrt(toLight.toLight);
;     direction = toLight * (1 / distance); cosine = shading_normal . direction.
;     cosine <= 0: the light is behind the surface, next bounce. Otherwise
;     contribution = (ray_color * emission) * cosine and an any-hit traversal up
;     to 0.999 distance (EXIT trace to Box's new entry).
;   visible (from Box's any_clear): accumulated += contribution, next bounce.
;   blocked (from Triangle's occluded): next bounce.
;   next bounce: bounce + 1; after the last bounce or with a zero ray_color EXIT
;     done, else direction = bounce_direction and a closest-hit trace (EXIT trace).
; Slot fields in: origin, shading_normal, ray_color, accumulated, path,
; bounce_direction. Out: contribution, direction, trace, accumulated, path.

.program shadow
.queue   trace  0
.queue   done   1

.alias origin       r0
.alias normal       r1
.alias color        r2
.alias light        r3
.alias to_light     r4
.alias distance     r5
.alias inverse      r6
.alias direction    r7
.alias cosine       r8
.alias contribution r9
.alias trace        r10
.alias material     r11
.alias accumulated  r12
.alias path         r13

.entry setup
        SLOAD     origin, origin
        SLOAD     normal, shading_normal
        SLOAD     color, ray_color
        RAND      light
        IMULHI    light.x, light.x, $light_count.x
.record light
        LOAD      light, light.x
        SUB       to_light, @V0, origin
        MOV       material.x, @material_id
        DOT       distance, to_light, to_light
        SQRT      distance, distance.x
        DIV       inverse, #1, distance
        MUL       direction, to_light, inverse.x
        DOT       cosine, normal, direction
        FLT       f0, #0, cosine.x
        BRN       f0, next_bounce                ; behind the surface: no light

.record material
        LOAD      material, material.x
        MUL       contribution, color, @emission
        MUL       contribution, contribution, cosine.x
        SSTORE    contribution, contribution
        SSTORE    direction, direction
        MOV       trace, #0
        MOV       trace.x, #int(1)                ; any hit
        MUL       trace.y, distance.x, #0.999
        SSTORE    trace, trace
        EXIT      trace

.entry visible
        SLOAD     accumulated, accumulated
        SLOAD     contribution, contribution
        ADD       accumulated, contribution, accumulated
        SSTORE    accumulated, accumulated
        JMP       next_bounce

.entry blocked
next_bounce:
        SLOAD     path, path
        SLOAD     color, ray_color
        IADD      path.x, path.x, #1
        SSTORE    path, path
        IEQ       f3, path.x, $bounce_count.x
        BR        f3, finish
        VZERO     f2, color
        BR        f2, finish
        SLOAD     direction, bounce_direction
        SSTORE    direction, direction
        SSTORE    trace, #(0, 1e10, 0)            ; closest hit up to 1e10
        EXIT      trace
finish: EXIT      done
