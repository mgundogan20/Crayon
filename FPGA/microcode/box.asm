; Box stage (roadmap step 6): BVH traversal, mirroring BVH.ClosestHit and
; BVH.Occluded node for node. A pass runs until it reaches a leaf (EXIT triangle:
; the Triangle engine tests it and sends the ray back to the continue entry) or
; the stack runs empty (EXIT closest_done / any_clear).
;   closest hit (trace.x = 0): the root box is tested first. At an inner node
;     both child boxes are tested against the closest hit so far and pushed far
;     child first, so the nearer one is popped next. A popped entry whose box
;     starts beyond the closest hit is skipped.
;   any hit (trace.x = 1): the root is pushed untested; a box is tested against
;     max_distance when it is popped; children are pushed left then right.
; Slab test: BoxRayIntersect's operations in its order. The record buffer holds
; the node, origin/inverse are the ray, tmax.x the limit; result flag f1 and
; entry distance near.x. It is written out four times (no calls in the ISA).
; Slot fields in: origin, direction (new), trace, inverse_direction and closest
; (continue). new writes inverse_direction, closest = (max_distance, 0, 0) and
; hit_triangle = -1. Leaf: candidate = (triangle index).
; Uniform: root_node.

.program box
.record  node
.queue   triangle      0
.queue   closest_done  1
.queue   any_clear     2

.alias origin      r0
.alias inverse     r1
.alias trace       r2
.alias closest     r3
.alias entry       r4     ; stack entry: .x node index, .y box entry distance
.alias t0          r5
.alias t1          r6
.alias near        r7
.alias far         r8
.alias direction   r9
.alias huge        r10
.alias children    r11    ; .x left, .y right of the inner node being visited
.alias left_entry  r12    ; .x entry distance of the left child
.alias tmax        r13

; f0 any-hit mode, f1 box hit (left child), f2 right child hit, f3 empty pop,
; f4 f5 scratch

; ---- new ray ---------------------------------------------------------------
.entry new
        SLOAD     trace, trace
        SLOAD     origin, origin
        SLOAD     direction, direction

        ; SafeInv per lane: |d| < 1e-8 -> +-1e30 (sign of d), otherwise 1/d
        DIV       inverse.x, #1, direction.x
        DIV       inverse.y, #1, direction.y
        DIV       inverse.z, #1, direction.z
        FLT       f4, #-1e-8, direction.x
        FLT.and   f4, direction.x, #1e-8
        FLT       f5, direction.x, #0
        SEL       huge.x, f5, #-1e30, #1e30
        SEL       inverse.x, f4, huge, inverse
        FLT       f4, #-1e-8, direction.y
        FLT.and   f4, direction.y, #1e-8
        FLT       f5, direction.y, #0
        SEL       huge.y, f5, #-1e30, #1e30
        SEL       inverse.y, f4, huge, inverse
        FLT       f4, #-1e-8, direction.z
        FLT.and   f4, direction.z, #1e-8
        FLT       f5, direction.z, #0
        SEL       huge.z, f5, #-1e30, #1e30
        SEL       inverse.z, f4, huge, inverse
        SSTORE    inverse_direction, inverse

        MOV       closest, #0
        MOV       closest.x, trace.y
        SSTORE    closest, closest
        MOV       t0, #int(-1)
        SSTORE    hit_triangle, t0

        IEQ       f0, trace.x, #int(1)
        MOV       entry.x, $root_node.x
        BR        f0, any_root

        ; Closest hit: test the root box against max_distance
        LOAD      node, $root_node.x
        MOV       tmax.x, trace.y
        SUB       t0, @minimum, origin
        MUL       t0, t0, inverse
        SUB       t1, @maximum, origin
        MUL       t1, t1, inverse
        MIN       near, t0, t1
        MAX       far, t0, t1
        MAX       near.x, near.x, near.y
        MAX       near.x, near.x, near.z
        MAX       near.x, near.x, #0
        MIN       far.x, far.x, far.y
        MIN       far.x, far.x, far.z
        MIN       far.x, far.x, tmax.x
        FLE       f1, near.x, far.x
        BRN       f1, empty
        MOV       entry.y, near.x
        PUSH.reset entry
        JMP       loop

any_root:
        MOV       entry.y, #0
        PUSH.reset entry
        JMP       loop

; ---- back from the Triangle engine ---------------------------------------
.entry continue
        SLOAD     trace, trace
        SLOAD     origin, origin
        SLOAD     inverse, inverse_direction
        SLOAD     closest, closest
        IEQ       f0, trace.x, #int(1)

loop:   POP       entry, f3
        BR        f3, empty
        BR        f0, any_visit

        ; Closest hit: a closer hit was found after this entry was pushed
        FLT       f4, closest.x, entry.y
        BR        f4, loop
        LOAD      node, entry.x
        IEQ       f4, @right.x, #int(-1)
        BR        f4, leaf

        ; Inner node: test both children against the closest hit so far
        MOV       children, @left
        MOV       tmax.x, closest.x
        LOAD      node, children.x
        SUB       t0, @minimum, origin
        MUL       t0, t0, inverse
        SUB       t1, @maximum, origin
        MUL       t1, t1, inverse
        MIN       near, t0, t1
        MAX       far, t0, t1
        MAX       near.x, near.x, near.y
        MAX       near.x, near.x, near.z
        MAX       near.x, near.x, #0
        MIN       far.x, far.x, far.y
        MIN       far.x, far.x, far.z
        MIN       far.x, far.x, tmax.x
        FLE       f1, near.x, far.x
        MOV       left_entry.x, near.x

        LOAD      node, children.y
        SUB       t0, @minimum, origin
        MUL       t0, t0, inverse
        SUB       t1, @maximum, origin
        MUL       t1, t1, inverse
        MIN       near, t0, t1
        MAX       far, t0, t1
        MAX       near.x, near.x, near.y
        MAX       near.x, near.x, near.z
        MAX       near.x, near.x, #0
        MIN       far.x, far.x, far.y
        MIN       far.x, far.x, far.z
        MIN       far.x, far.x, tmax.x
        FLE       f2, near.x, far.x

        ; Push the far child first so the near child is popped next
        BRN       f1, right_only
        BRN       f2, left_only
        FLE       f4, left_entry.x, near.x
        BRN       f4, left_is_far
        MOV       entry.x, children.y        ; tL <= tR: right is far
        MOV       entry.y, near.x
        PUSH      entry
        MOV       entry.x, children.x
        MOV       entry.y, left_entry.x
        PUSH      entry
        JMP       loop
left_is_far:
        MOV       entry.x, children.x
        MOV       entry.y, left_entry.x
        PUSH      entry
        MOV       entry.x, children.y
        MOV       entry.y, near.x
        PUSH      entry
        JMP       loop
left_only:
        MOV       entry.x, children.x
        MOV       entry.y, left_entry.x
        PUSH      entry
        JMP       loop
right_only:
        BRN       f2, loop
        MOV       entry.x, children.y
        MOV       entry.y, near.x
        PUSH      entry
        JMP       loop

        ; Any hit: test the popped box against max_distance
any_visit:
        LOAD      node, entry.x
        MOV       tmax.x, trace.y
        SUB       t0, @minimum, origin
        MUL       t0, t0, inverse
        SUB       t1, @maximum, origin
        MUL       t1, t1, inverse
        MIN       near, t0, t1
        MAX       far, t0, t1
        MAX       near.x, near.x, near.y
        MAX       near.x, near.x, near.z
        MAX       near.x, near.x, #0
        MIN       far.x, far.x, far.y
        MIN       far.x, far.x, far.z
        MIN       far.x, far.x, tmax.x
        FLE       f1, near.x, far.x
        BRN       f1, loop
        IEQ       f4, @right.x, #int(-1)
        BR        f4, leaf
        MOV       entry, #0
        MOV       entry.x, @left.x
        PUSH      entry
        MOV       entry.x, @right.x
        PUSH      entry
        JMP       loop

leaf:   SSTORE    candidate, @left
        EXIT      triangle

empty:  BR        f0, any_done
        EXIT      closest_done
any_done:
        EXIT      any_clear
