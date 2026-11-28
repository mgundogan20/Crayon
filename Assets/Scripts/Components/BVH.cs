using UnityEngine;

// Builds the scene BVH once FakePGA has gathered the triangles. Construction and traversal live in
// BvhCore (no UnityEngine dependency) so the FPGA reference tools use the identical tree.
public class BVH : MonoBehaviour
{
    private RtNode[] nodes = new RtNode[0];

    // Flat node array; the root is the last node and leaf ids index FakePGA.rtTriangles
    public RtNode[] Nodes => nodes;

    // Set once createTree finishes, so FakePGA knows when it can start tracing
    public bool IsBuilt { get; private set; }

    public bool drawLeafBoxes = false;

    void Start()
    {
        Invoke("createTree", 0.01f);
    }

    void createTree()
    {
        Debug.Log("Starting tree gen");
        FakePGA fake = GameObject.FindWithTag("FPGA").GetComponent<FakePGA>();
        nodes = BvhCore.Build(fake.rtTriangles);
        Debug.Log($"BVH built: {fake.rtTriangles.Length} triangles, {nodes.Length} nodes");
        IsBuilt = true;
    }

    // Closest-hit traversal; returns the triangle index or -1 (see BvhCore.ClosestHit)
    public int ClosestHit(RayVector3 origin, RayVector3 direction, RtTriangle[] tris,
                          ref float bestT, out float u, out float v)
    {
        return BvhCore.ClosestHit(nodes, tris, origin, direction, ref bestT, out u, out v);
    }

    void OnDrawGizmos()
    {
        if (!drawLeafBoxes || nodes == null) return;
        foreach (RtNode n in nodes)
        {
            Gizmos.color = n.IsLeaf ? Color.green : Color.blue;
            Vector3 min = new Vector3(n.min.x, n.min.y, n.min.z);
            Vector3 max = new Vector3(n.max.x, n.max.y, n.max.z);
            Gizmos.DrawWireCube((min + max) * 0.5f, max - min);
        }
    }
}
