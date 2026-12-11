using System.Runtime.InteropServices;
using Rhino.PlugIns;

namespace RhinoMaxSync;

[Guid("e8d48262-f234-4573-8d3d-dcfb32ec48fe")]
public sealed class RhinoMaxSyncPlugin : PlugIn
{
    public RhinoMaxSyncPlugin()
    {
        Instance = this;
    }

    public static RhinoMaxSyncPlugin Instance { get; private set; } = null!;
}
