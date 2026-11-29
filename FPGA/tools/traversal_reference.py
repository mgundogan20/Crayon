"""Float32 reference of the C# traversal, and test scenes (roadmap step 6).

  intersect_triangle   FakePGA.IntersectTriangle (Unity's Cross/Dot formulas)
  closest_hit          BVH.ClosestHit: (triangle index or -1, t, u, v)
  occluded             BVH.Occluded: True if any hit with 1e-7 < t < max_distance
  build_bvh            a median-split BVH laid out like BVH.cs builds it
                       (leaf i holds triangle i, inner nodes after their
                       children, root last); any valid tree will do here, the
                       traversal is what is under test
  tree_scene           the hand-built tree and rays of bvh_traversal_tb
  random_scene         random triangles (some axis-aligned: zero-thickness
                       boxes) and rays (some axis-parallel or with tiny
                       components: the SafeInv path), both modes

Everything is numpy.float32 with C#'s operation order. Records are lists of
32-bit words in the hardware layout (node <2i6f>, triangle <i18f>).
"""
import numpy

f32 = numpy.float32
EPSILON = f32(1e-7)
SAFE_INVERSE_MINIMUM = f32(1e-8)
HUGE = f32(1e30)
STACK_SIZE = 64
CLOSEST, ANY = 0, 1


def word(value):
    return int(numpy.frombuffer(f32(value).tobytes(), dtype=numpy.uint32)[0])


def vector_words(vector):
    return [word(component) for component in vector]


def as_vector(values):
    return tuple(f32(component) for component in values)


# ---- C# ports --------------------------------------------------------------

def cross(a, b):
    return (a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0])


def dot(a, b):
    return (a[0] * b[0] + a[1] * b[1]) + a[2] * b[2]


def intersect_triangle(V0, E1, E2, origin, direction):
    """(hit, t, u, v), like FakePGA.IntersectTriangle (any t; the caller checks the range)."""
    P = cross(direction, E2)
    determinant = dot(E1, P)
    if -EPSILON < determinant < EPSILON:
        return False, None, None, None
    inverse = f32(1) / determinant
    T = tuple(origin[lane] - V0[lane] for lane in range(3))
    u = dot(T, P) * inverse
    if u < 0 or u > 1:
        return False, None, None, None
    Q = cross(T, E1)
    v = dot(direction, Q) * inverse
    if v < 0 or u + v > 1:
        return False, None, None, None
    t = dot(E2, Q) * inverse
    return True, t, u, v


def safe_inverse(component):
    if -SAFE_INVERSE_MINIMUM < component < SAFE_INVERSE_MINIMUM:
        return -HUGE if component < 0 else HUGE
    return f32(1) / component


def box_ray_intersect(minimum, maximum, origin, inverse, t_maximum):
    """BVH.BoxRayIntersect: (hit, entry distance)."""
    near, far = [], []
    for lane in range(3):
        t0 = (minimum[lane] - origin[lane]) * inverse[lane]
        t1 = (maximum[lane] - origin[lane]) * inverse[lane]
        near.append(t0 if t0 < t1 else t1)
        far.append(t1 if t0 < t1 else t0)
    t_near = near[0] if near[0] > near[1] else near[1]
    t_near = t_near if t_near > near[2] else near[2]
    t_near = t_near if t_near > 0 else f32(0)
    t_far = far[0] if far[0] < far[1] else far[1]
    t_far = t_far if t_far < far[2] else far[2]
    t_far = t_far if t_far < t_maximum else t_maximum
    return t_near <= t_far, t_near


def closest_hit(scene, origin, direction, max_distance):
    """BVH.ClosestHit: (triangle or -1, t, u, v); a miss gives (-1, max_distance, 0, 0)."""
    nodes, triangles = scene["nodes"], scene["triangles"]
    inverse = tuple(safe_inverse(component) for component in direction)
    best_t, best_u, best_v, best_triangle = f32(max_distance), f32(0), f32(0), -1
    root = len(nodes) - 1
    hit, t_root = box_ray_intersect(nodes[root][2], nodes[root][3], origin, inverse, best_t)
    if not hit:
        return best_triangle, best_t, best_u, best_v
    stack = [(root, t_root)]
    while stack:
        index, entry = stack.pop()
        if entry > best_t:
            continue
        left, right, _, _ = nodes[index]
        if right == -1:
            V0, E1, E2 = triangles[left]
            hit, t, u, v = intersect_triangle(V0, E1, E2, origin, direction)
            if hit and t > EPSILON and t < best_t:
                best_t, best_u, best_v, best_triangle = t, u, v, left
            continue
        hit_left, t_left = box_ray_intersect(nodes[left][2], nodes[left][3], origin, inverse, best_t)
        hit_right, t_right = box_ray_intersect(nodes[right][2], nodes[right][3], origin, inverse, best_t)
        if hit_left and hit_right:
            if t_left <= t_right:
                stack += [(right, t_right), (left, t_left)]
            else:
                stack += [(left, t_left), (right, t_right)]
        elif hit_left:
            stack.append((left, t_left))
        elif hit_right:
            stack.append((right, t_right))
        if len(stack) > STACK_SIZE:
            raise RuntimeError("stack overflow")
    return best_triangle, best_t, best_u, best_v


def occluded(scene, origin, direction, max_distance):
    """BVH.Occluded."""
    nodes, triangles = scene["nodes"], scene["triangles"]
    inverse = tuple(safe_inverse(component) for component in direction)
    max_distance = f32(max_distance)
    stack = [len(nodes) - 1]
    while stack:
        left, right, minimum, maximum = nodes[stack.pop()]
        hit, _ = box_ray_intersect(minimum, maximum, origin, inverse, max_distance)
        if not hit:
            continue
        if right == -1:
            V0, E1, E2 = triangles[left]
            hit, t, _, _ = intersect_triangle(V0, E1, E2, origin, direction)
            if hit and t > EPSILON and t < max_distance:
                return True
            continue
        stack += [left, right]
        if len(stack) > STACK_SIZE:
            raise RuntimeError("stack overflow")
    return False


# ---- scenes -------------------------------------------------------------------

def triangle_bounds(V0, E1, E2):
    corners = [V0, tuple(V0[lane] + E1[lane] for lane in range(3)), tuple(V0[lane] + E2[lane] for lane in range(3))]
    return (tuple(min(corner[lane] for corner in corners) for lane in range(3)),
            tuple(max(corner[lane] for corner in corners) for lane in range(3)))


def build_bvh(triangles):
    """Leaf i = triangle i; inner nodes follow their children; the root is last."""
    nodes = []
    for index, (V0, E1, E2) in enumerate(triangles):
        minimum, maximum = triangle_bounds(V0, E1, E2)
        nodes.append((index, -1, minimum, maximum))

    def centroid(index):
        minimum, maximum = nodes[index][2], nodes[index][3]
        return [float(minimum[lane]) + float(maximum[lane]) for lane in range(3)]

    def build(leaves):
        if len(leaves) == 1:
            return leaves[0]
        centroids = [centroid(leaf) for leaf in leaves]
        spread = [max(c[lane] for c in centroids) - min(c[lane] for c in centroids) for lane in range(3)]
        axis = spread.index(max(spread))
        ordered = [leaf for _, leaf in sorted(zip([c[axis] for c in centroids], leaves))]
        left = build(ordered[:len(ordered) // 2])
        right = build(ordered[len(ordered) // 2:])
        minimum = tuple(min(nodes[left][2][lane], nodes[right][2][lane]) for lane in range(3))
        maximum = tuple(max(nodes[left][3][lane], nodes[right][3][lane]) for lane in range(3))
        nodes.append((left, right, minimum, maximum))
        return len(nodes) - 1

    root = build(list(range(len(triangles))))
    assert root == len(nodes) - 1
    return nodes


def node_record(node):
    left, right, minimum, maximum = node
    return [left & 0xFFFFFFFF, right & 0xFFFFFFFF] + vector_words(minimum) + vector_words(maximum)


def triangle_record(V0, E1, E2, material_id=0):
    return [material_id & 0xFFFFFFFF] + vector_words(V0) + vector_words(E1) + vector_words(E2) \
        + vector_words((0, 0, 1)) * 3


def scene_records(scene):
    return {"node": [node_record(node) for node in scene["nodes"]],
            "triangle": [triangle_record(*triangle) for triangle in scene["triangles"]]}


def tree_scene():
    """bvh_traversal_tb: three unit right triangles; node 3 = (0, 1), root 4 = (3, 2)."""
    def triangle_at(x, z):
        return as_vector((x, 0, z)), as_vector((1, 0, 0)), as_vector((0, 1, 0))
    triangles = [triangle_at(0, 0), triangle_at(0, -1), triangle_at(5, 0)]
    nodes = [(0, -1, as_vector((0, 0, 0)), as_vector((1, 1, 0))),
             (1, -1, as_vector((0, 0, -1)), as_vector((1, 1, -1))),
             (2, -1, as_vector((5, 0, 0)), as_vector((6, 1, 0))),
             (0, 1, as_vector((0, 0, -1)), as_vector((1, 1, 0))),
             (3, 2, as_vector((0, 0, -1)), as_vector((6, 1, 0)))]
    rays = [  # (label, mode, origin, direction, max_distance)
        ("above", CLOSEST, (0.25, 0.25, 5), (0, 0, -1), 1e10),
        ("below", CLOSEST, (0.25, 0.5, -5), (0, 0, 1), 1e10),
        ("right", CLOSEST, (5.5, 0.25, 5), (0, 0, -1), 1e10),
        ("gap", CLOSEST, (3, 0.5, 5), (0, 0, -1), 1e10),
        ("outside", CLOSEST, (10, 10, 10), (0, 1, 0), 1e10),
        ("oblique", CLOSEST, (5.25, 5, 0.25), (0, -1, -0.05), 1e10),
        ("limited closest", CLOSEST, (0.25, 0.25, 5), (0, 0, -1), 4.9),
        ("any", ANY, (0.25, 0.25, 5), (0, 0, -1), 100),
        ("any short", ANY, (0.25, 0.25, 5), (0, 0, -1), 4.9),
        ("any between", ANY, (0.25, 0.25, 5), (0, 0, -1), 5.5),
        ("any gap", ANY, (3, 0.5, 5), (0, 0, -1), 100),
        ("any away", ANY, (0.25, 0.25, 5), (0, 0, 1), 100),
    ]
    rays = [(label, mode, as_vector(origin), as_vector(direction), f32(limit))
            for label, mode, origin, direction, limit in rays]
    # bvh_traversal_tb's known answers: (hit triangle or None)
    expected = {"above": 0, "below": 1, "right": 2, "gap": None, "outside": None, "oblique": 2,
                "limited closest": None, "any": "hit", "any short": None, "any between": "hit",
                "any gap": None, "any away": None}
    return {"triangles": triangles, "nodes": nodes, "rays": rays, "expected": expected}


def random_scene(random, triangle_count, ray_count):
    triangles = []
    for index in range(triangle_count):
        V0 = random.uniform(-5, 5, 3)
        E1, E2 = random.uniform(-1.5, 1.5, 3), random.uniform(-1.5, 1.5, 3)
        if index % 8 == 0:   # axis-aligned: zero thickness along one axis
            axis = random.randint(3)
            E1[axis] = 0
            E2[axis] = 0
        triangles.append((as_vector(V0), as_vector(E1), as_vector(E2)))
    scene = {"triangles": triangles, "nodes": build_bvh(triangles)}
    rays = []
    for index in range(ray_count):
        mode = ANY if index % 3 == 2 else CLOSEST
        V0, E1, E2 = [numpy.array(vector, dtype=float) for vector in triangles[random.randint(triangle_count)]]
        target = V0 + random.uniform(-0.2, 0.8) * E1 + random.uniform(-0.2, 0.8) * E2
        origin = random.uniform(-9, 9, 3)
        direction = target - origin
        kind = index % 10
        if kind == 3:      # axis-parallel: two exact zeros
            axis = random.randint(3)
            direction = numpy.zeros(3)
            direction[axis] = random.choice([-1.0, 1.0])
            origin = target.copy()
            origin[axis] -= direction[axis] * random.uniform(2, 9)
        elif kind == 5:    # a tiny component (|d| < 1e-8)
            direction[random.randint(3)] = random.choice([-1.0, 1.0]) * 3e-9
        elif kind == 7:    # random direction
            direction = random.uniform(-1, 1, 3)
        distance = float(numpy.linalg.norm(target - origin))
        if mode == CLOSEST:
            limit = 1e10 if random.rand() < 0.7 else distance * random.uniform(0.3, 1.5)
        else:              # like a shadow ray: up to a point, sometimes short of it
            limit = distance * random.uniform(0.6, 2.0) / max(float(numpy.linalg.norm(direction)), 1e-30)
        rays.append(("random %d" % index, mode, as_vector(origin), as_vector(direction), f32(limit)))
    scene["rays"] = rays
    return scene


def reference_result(scene, mode, origin, direction, limit):
    """What the traversal must produce: ('closest', triangle, t, u, v) or ('any', occluded)."""
    if mode == CLOSEST:
        return ("closest",) + closest_hit(scene, origin, direction, limit)
    return ("any", occluded(scene, origin, direction, limit))
