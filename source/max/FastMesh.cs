using System;
using System.IO;
using System.Globalization;
using System.Collections.Generic;
using Autodesk.Max;

[assembly:System.Reflection.AssemblyVersion("0.2.0.0")]
namespace RhinoMaxSync020 {
public static class FastMesh {
    struct Point {
        public float x,y,z;
        public Point(string[] p) {
            x = Number(p[1]); y = Number(p[2]); z = p.Length == 4 ? Number(p[3]) : 0;
        }
        static float Number(string s) {
            float f = float.Parse(s, NumberStyles.Float, CultureInfo.InvariantCulture);
            if (float.IsInfinity(f) || float.IsNaN(f)) throw new InvalidDataException(s);
            return f;
        }
    }
    struct Corner {
        public int v,t;
        public Corner(string s) {
            int slash = s.IndexOf('/');
            v = int.Parse(slash < 0 ? s : s.Substring(0,slash)) - 1;
            t = slash < 0 ? v : int.Parse(s.Substring(slash+1)) - 1;
        }
    }
    struct Tri {
        public Corner a,b,c;
        public int hidden;
        public Tri(Corner x, Corner y, Corner z, int edge) {
            a=x; b=y; c=z; hidden=edge;
        }
    }
    class Data {
        internal List<Point> vertices = new List<Point>();
        internal List<Point> uv = new List<Point>();
        internal List<Tri> faces = new List<Tri>();
        internal Data(string path) {
            foreach (string line in File.ReadLines(path)) {
                if (line.Length==0 || line[0]=='#') continue;
                var p=line.Split(' ');
                if (p[0]=="v" && p.Length==4) vertices.Add(new Point(p));
                else if (p[0]=="vt" && p.Length==3) uv.Add(new Point(p));
                else if (p[0]=="f" && (p.Length==4 || p.Length==5)) {
                    var a=new Corner(p[1]); var b=new Corner(p[2]); var c=new Corner(p[3]);
                    faces.Add(new Tri(a,b,c,p.Length==5 ? 3 : 0));
                    if (p.Length==5) faces.Add(new Tri(a,c,new Corner(p[4]),1));
                } else throw new InvalidDataException("Unsupported mesh record");
            }
            if (vertices.Count==0 || faces.Count==0) throw new InvalidDataException("Empty mesh");
            foreach(var f in faces) { Check(f.a); Check(f.b); Check(f.c); }
        }
        void Check(Corner c) {
            if ((uint)c.v>=vertices.Count || (uv.Count>0 && (uint)c.t>=uv.Count))
                throw new InvalidDataException("Invalid mesh index");
        }
    }
    // Write only to a fresh Editable Mesh on Max's main thread.
    public static string Fill(int handle,string path) {
        try {
            var d=new Data(path);
            var node=GlobalInterface.Instance.COREInterface.GetINodeByHandle((uint)handle);
            var mesh=((ITriObject)node.ObjectRef).Mesh;
            if(mesh.NumVerts!=0 || mesh.NumFaces!=0) return "Expected empty mesh";
            if(!mesh.SetNumVerts(d.vertices.Count,false,false) ||
               !mesh.SetNumFaces(d.faces.Count,false,false)) return "Mesh allocation failed";
            for(int i=0;i<d.vertices.Count;i++) {
                var p=d.vertices[i]; mesh.SetVert(i,p.x,p.y,p.z);
            }
            IList<ITVFace> tv=null;
            if(d.uv.Count>0) {
                mesh.SetMapSupport(1,true);
                if(!mesh.SetNumTVerts(d.uv.Count,false) || !mesh.SetNumTVFaces(d.faces.Count,false,0))
                    return "UV allocation failed";
                for(int i=0;i<d.uv.Count;i++) {
                    var p=d.uv[i]; mesh.SetTVert(i,p.x,p.y,0);
                }
                tv=mesh.MapFaces(1);
            }
            for(int i=0;i<d.faces.Count;i++) {
                var f=d.faces[i]; var face=mesh.GetFace(i);
                face.SetVerts(f.a.v,f.b.v,f.c.v);
                face.MatID=0; face.SmGroup=1;
                face.SetEdgeVisFlags(f.hidden==1 ? EdgeVisibility.Invis : EdgeVisibility.Vis,
                    EdgeVisibility.Vis,f.hidden==3 ? EdgeVisibility.Invis : EdgeVisibility.Vis);
                if(tv!=null) tv[i].SetTVerts(f.a.t,f.b.t,f.c.t);
            }
            mesh.InvalidateTopologyCache(); mesh.InvalidateGeomCache();
            return "OK";
        } catch(Exception e) { return e.Message; }
    }
}
}
