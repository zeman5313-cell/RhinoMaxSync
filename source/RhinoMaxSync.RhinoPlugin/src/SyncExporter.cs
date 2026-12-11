using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Buffers.Binary;
using Rhino;
using Rhino.DocObjects;
using Rhino.Geometry;
using Rhino.Render;

namespace RhinoMaxSync;

public static class SyncExporter
{
    public static SyncExportResult ExportDocument(
        RhinoDoc doc,
        IReadOnlySet<Guid>? maxObjectIds = null,
        string? manifestSourceId = null,
        string? manifestSourceLabel = null,
        bool forceFullSync = false)
    {
        var cache = SyncDocumentCache.ForDocument(doc);
        var root = cache.RootPath;
        var objectsRoot = Path.Combine(root, "objects");
        // Older snapshots were written before Max confirmed that it applied them.
        var snapshotPath = Path.Combine(root, "snapshot-v9.tsv");

        Directory.CreateDirectory(objectsRoot);

        var manifestPath = Path.Combine(root, $"manifest-{Guid.NewGuid():N}.tsv");
        var exported = new List<ManifestObject>();
        var deleted = new List<Guid>();
        var currentSnapshot = new Dictionary<Guid, string>();
        var previousSnapshot = SyncSnapshot.Load(snapshotPath);
        var exportBatchId = Guid.NewGuid().ToString("N");

        if (!forceFullSync && cache.CanUseWithoutScanning(doc, previousSnapshot, maxObjectIds))
        {
            ManifestWriter.Write(manifestPath, doc, cache, Array.Empty<ManifestObject>(), Array.Empty<Guid>(), false, manifestSourceId, manifestSourceLabel);
            return new SyncExportResult(manifestPath, 0, 0, 0, false, true);
        }

        var sourceStateBeforeScan = cache.CaptureStableSourceState(doc);
        var fullSync = forceFullSync || previousSnapshot.Count == 0;
        var skipped = 0;

        foreach (var rhinoObject in doc.Objects.GetObjectList(ObjectType.AnyObject))
        {
            if (ShouldSkip(rhinoObject))
            {
                skipped++;
                continue;
            }

            var exportObjects = MeshExtractor.ExtractObjects(doc, cache, rhinoObject);
            if (exportObjects.Count == 0)
            {
                skipped++;
                continue;
            }

            foreach (var exportObject in exportObjects)
            {
                currentSnapshot[exportObject.Id] = exportObject.Signature;

                var missingFromMax = maxObjectIds != null && !maxObjectIds.Contains(exportObject.Id);
                if (!fullSync &&
                    !missingFromMax &&
                    previousSnapshot.TryGetValue(exportObject.Id, out var previousSignature) &&
                    string.Equals(previousSignature, exportObject.Signature, StringComparison.Ordinal))
                {
                    continue;
                }

                var objectPath = Path.Combine(objectsRoot, $"{exportObject.Id:N}_{exportBatchId}.rmsmesh");
                RhinoMaxMeshWriter.Write(objectPath, exportObject.Meshes, exportObject.Id, exportObject.Name);

                exported.Add(new ManifestObject(
                    exportObject.Id,
                    exportObject.Name,
                    exportObject.Layer,
                    objectPath,
                    exportObject.Material,
                    Transform.Identity,
                    exportObject.GroupKey,
                    exportObject.GroupName));
            }
        }

        foreach (var previousId in previousSnapshot.Keys)
        {
            if (!currentSnapshot.ContainsKey(previousId))
                deleted.Add(previousId);
        }

        if (maxObjectIds != null)
        {
            foreach (var maxObjectId in maxObjectIds)
            {
                if (!currentSnapshot.ContainsKey(maxObjectId) && !deleted.Contains(maxObjectId))
                    deleted.Add(maxObjectId);
            }
        }

        ManifestWriter.Write(manifestPath, doc, cache, exported, deleted, fullSync, manifestSourceId, manifestSourceLabel);
        return new SyncExportResult(manifestPath, exported.Count, deleted.Count, skipped, fullSync, false,
            confirmedDoc =>
            {
                cache.InvalidateStableSourceState();
                SyncSnapshot.Save(snapshotPath, currentSnapshot);
                cache.SaveStableSourceState(confirmedDoc, sourceStateBeforeScan, currentSnapshot.Count);
            });
    }

    private static bool ShouldSkip(RhinoObject rhinoObject)
    {
        if (rhinoObject.IsDeleted)
            return true;

        if (rhinoObject.IsHidden)
            return true;

        if (rhinoObject.ObjectType is ObjectType.Light or ObjectType.ClipPlane or ObjectType.Grip)
            return true;

        return false;
    }

    private static string Sanitize(string? value, string fallback)
    {
        var source = string.IsNullOrWhiteSpace(value) ? fallback : value;
        var invalid = Path.GetInvalidFileNameChars();
        return new string(source.Select(ch => invalid.Contains(ch) ? '_' : ch).ToArray());
    }

}

public sealed record SyncExportResult(
    string ManifestPath,
    int ExportedCount,
    int DeletedCount,
    int SkippedCount,
    bool FullSync,
    bool PersistentCacheHit,
    Action<RhinoDoc>? Commit = null);

public sealed class SyncDocumentCache
{
    private const int CacheVersion = 1;
    private const string StateFileName = "document-state-v2.json";
    private const string AdoptedSourceFileName = "adopted-source-v1.tsv";

    private SyncDocumentCache(string rootPath, string sourceIdentity, string sourceId, string sourceLabel, bool persistent)
    {
        RootPath = rootPath;
        SourceIdentity = sourceIdentity;
        SourceId = sourceId;
        SourceLabel = sourceLabel;
        Persistent = persistent;
    }

    public string RootPath { get; }

    public string SourceId { get; }

    public string SourceLabel { get; }

    private string SourceIdentity { get; }

    private bool Persistent { get; }

    public AdoptedSyncSource? LoadAdoptedSource()
    {
        var path = Path.Combine(RootPath, AdoptedSourceFileName);
        if (!File.Exists(path))
            return null;

        try
        {
            var fields = File.ReadLines(path, Encoding.UTF8).FirstOrDefault()?.Split('\t');
            if (fields == null || fields.Length < 3 || !string.Equals(fields[0], "RhinoMaxSyncAdoptedSourceV1", StringComparison.Ordinal))
                return null;

            var sourceId = fields[1];
            if (string.IsNullOrWhiteSpace(sourceId))
                return null;

            var sourceLabel = string.IsNullOrWhiteSpace(fields[2]) ? SourceLabel : fields[2];
            return new AdoptedSyncSource(sourceId, sourceLabel);
        }
        catch
        {
            return null;
        }
    }

    public void SaveAdoptedSource(string sourceId, string sourceLabel)
    {
        if (string.IsNullOrWhiteSpace(sourceId))
            return;

        Directory.CreateDirectory(RootPath);
        var path = Path.Combine(RootPath, AdoptedSourceFileName);
        var temporaryPath = path + ".tmp";
        var safeSourceId = sourceId.Replace("\t", " ", StringComparison.Ordinal).Trim();
        var safeSourceLabel = (string.IsNullOrWhiteSpace(sourceLabel) ? SourceLabel : sourceLabel)
            .Replace("\t", " ", StringComparison.Ordinal)
            .Replace("\r", " ", StringComparison.Ordinal)
            .Replace("\n", " ", StringComparison.Ordinal)
            .Trim();
        File.WriteAllText(temporaryPath, $"RhinoMaxSyncAdoptedSourceV1\t{safeSourceId}\t{safeSourceLabel}", Encoding.UTF8);
        File.Move(temporaryPath, path, true);
    }

    public static SyncDocumentCache ForDocument(RhinoDoc doc)
    {
        if (!string.IsNullOrWhiteSpace(doc.Path))
        {
            var fullPath = Path.GetFullPath(doc.Path);
            var identity = NormalizePath(fullPath);
            var hash = SourceHash(identity);
            var modelName = SanitizeCacheName(Path.GetFileNameWithoutExtension(fullPath), "Model");
            var localData = System.Environment.GetFolderPath(System.Environment.SpecialFolder.LocalApplicationData);
            var root = Path.Combine(localData, "RhinoMaxSync", "DocumentCache", $"{modelName}_{hash}");
            return new SyncDocumentCache(root, identity, hash, Path.GetFileName(fullPath), true);
        }

        var temporaryIdentity = $"unsaved:{doc.RuntimeSerialNumber}:{doc.Name}";
        var temporaryLabel = string.IsNullOrWhiteSpace(doc.Name) ? "Untitled" : doc.Name;
        var temporaryRoot = Path.Combine(
            Path.GetTempPath(),
            "RhinoMaxSync",
            "Unsaved",
            $"{SanitizeCacheName(doc.Name, "Untitled")}_{doc.RuntimeSerialNumber}");
        return new SyncDocumentCache(temporaryRoot, temporaryIdentity, SourceHash(temporaryIdentity), temporaryLabel, false);
    }

    private static string SourceHash(string identity)
    {
        return Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(identity)))[..24];
    }

    public bool CanUseWithoutScanning(
        RhinoDoc doc,
        IReadOnlyDictionary<Guid, string> snapshot,
        IReadOnlySet<Guid>? maxObjectIds)
    {
        if (!Persistent || snapshot.Count == 0 || maxObjectIds == null)
            return false;

        if (snapshot.Count != maxObjectIds.Count || !maxObjectIds.SetEquals(snapshot.Keys))
            return false;

        var currentSourceState = CaptureStableSourceState(doc);
        var cachedState = LoadState();
        return currentSourceState != null &&
               cachedState != null &&
               cachedState.CacheVersion == CacheVersion &&
               string.Equals(cachedState.SourceIdentity, SourceIdentity, StringComparison.Ordinal) &&
               cachedState.SourceLength == currentSourceState.SourceLength &&
               cachedState.SourceLastWriteUtcTicks == currentSourceState.SourceLastWriteUtcTicks &&
               cachedState.SnapshotObjectCount == snapshot.Count;
    }

    public SyncSourceState? CaptureStableSourceState(RhinoDoc doc)
    {
        if (!Persistent || doc.Modified || string.IsNullOrWhiteSpace(doc.Path) || !File.Exists(doc.Path))
            return null;

        var file = new FileInfo(doc.Path);
        return new SyncSourceState(file.Length, file.LastWriteTimeUtc.Ticks);
    }

    public void InvalidateStableSourceState() => File.Delete(Path.Combine(RootPath, StateFileName));

    public void SaveStableSourceState(RhinoDoc doc, SyncSourceState? stateBeforeScan, int snapshotObjectCount)
    {
        var statePath = Path.Combine(RootPath, StateFileName);
        var stateAfterScan = CaptureStableSourceState(doc);
        if (stateAfterScan == null || stateAfterScan != stateBeforeScan)
            return;

        Directory.CreateDirectory(RootPath);
        var state = new SyncDocumentCacheState(
            CacheVersion,
            SourceIdentity,
            stateAfterScan.SourceLength,
            stateAfterScan.SourceLastWriteUtcTicks,
            snapshotObjectCount,
            DateTime.UtcNow);
        var temporaryPath = statePath + ".tmp";
        File.WriteAllText(temporaryPath, JsonSerializer.Serialize(state), Encoding.UTF8);
        File.Move(temporaryPath, statePath, true);
    }

    private SyncDocumentCacheState? LoadState()
    {
        var statePath = Path.Combine(RootPath, StateFileName);
        if (!File.Exists(statePath))
            return null;

        try
        {
            return JsonSerializer.Deserialize<SyncDocumentCacheState>(File.ReadAllText(statePath, Encoding.UTF8));
        }
        catch
        {
            return null;
        }
    }

    private static string NormalizePath(string path)
    {
        return Path.GetFullPath(path)
            .TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar)
            .ToUpperInvariant();
    }

    private static string SanitizeCacheName(string? value, string fallback)
    {
        var source = string.IsNullOrWhiteSpace(value) ? fallback : value;
        var invalid = Path.GetInvalidFileNameChars();
        return new string(source.Select(ch => invalid.Contains(ch) ? '_' : ch).ToArray());
    }
}

public sealed record SyncSourceState(long SourceLength, long SourceLastWriteUtcTicks);

public sealed record AdoptedSyncSource(string SourceId, string SourceLabel);

public sealed record SyncDocumentCacheState(
    int CacheVersion,
    string SourceIdentity,
    long SourceLength,
    long SourceLastWriteUtcTicks,
    int SnapshotObjectCount,
    DateTime SavedUtc);

public sealed record ManifestObject(
    Guid Id,
    string Name,
    string Layer,
    string ObjPath,
    SyncMaterial Material,
    Transform Transform,
    string GroupKey,
    string GroupName);

public sealed record SyncMaterial(string Key, string Name, int Red, int Green, int Blue, double Opacity, string BitmapPath);

public static class MaterialContentKey
{
    public static string Create(string name, int red, int green, int blue, double opacity, string bitmapPath)
    {
        var value = string.Join("\u001F",
            name,
            red.ToString(CultureInfo.InvariantCulture),
            green.ToString(CultureInfo.InvariantCulture),
            blue.ToString(CultureInfo.InvariantCulture),
            opacity.ToString("R", CultureInfo.InvariantCulture),
            bitmapPath.Replace('/', '\\').ToUpperInvariant());

        return Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(value)));
    }
}

public sealed record GroupInfo(string Key, string Name)
{
    public static GroupInfo None { get; } = new("", "");

    public static GroupInfo ForObject(RhinoDoc doc, RhinoObject rhinoObject)
    {
        var groups = rhinoObject.Attributes.GetGroupList();
        if (groups == null || groups.Length == 0)
            return None;

        var groupIndex = groups[0];
        var groupName = "";
        try
        {
            groupName = doc.Groups.GroupName(groupIndex) ?? "";
        }
        catch
        {
            groupName = "";
        }

        if (string.IsNullOrWhiteSpace(groupName))
            groupName = $"RhinoGroup_{groupIndex}";

        return new GroupInfo($"rhino-group:{groupIndex}:{groupName}", groupName);
    }

    public static GroupInfo ForBlockInstance(InstanceObject instanceObject)
    {
        var definitionName = instanceObject.InstanceDefinition?.Name ?? "Block";
        var instanceName = string.IsNullOrWhiteSpace(instanceObject.Name)
            ? definitionName
            : instanceObject.Name;

        return new GroupInfo($"rhino-block:{instanceObject.Id:D}", instanceName);
    }
}

public sealed record SyncMeshObject(
    Guid Id,
    string Name,
    string Layer,
    SyncMaterial Material,
    IReadOnlyList<Mesh> Meshes,
    string GroupKey,
    string GroupName,
    string Signature);

public static class ManifestWriter
{
    public static void Write(
        string manifestPath,
        RhinoDoc doc,
        SyncDocumentCache cache,
        IReadOnlyList<ManifestObject> objects,
        IReadOnlyList<Guid> deletedObjects,
        bool fullSync,
        string? manifestSourceId = null,
        string? manifestSourceLabel = null)
    {
        using var writer = new StreamWriter(manifestPath, false, System.Text.Encoding.UTF8);
        var sourceId = string.IsNullOrWhiteSpace(manifestSourceId) ? cache.SourceId : manifestSourceId;
        var sourceLabel = string.IsNullOrWhiteSpace(manifestSourceLabel) ? cache.SourceLabel : manifestSourceLabel;

        writer.WriteLine("# RhinoMaxSyncManifestV1");
        writer.WriteLine($"# mode\t{(fullSync ? "full" : "incremental")}");
        writer.WriteLine($"# document\t{EscapeField(doc.Name ?? "Untitled")}");
        writer.WriteLine($"# source_id\t{EscapeField(sourceId ?? "")}");
        writer.WriteLine($"# source_label\t{EscapeField(sourceLabel ?? "")}");
        writer.WriteLine($"# units\t{EscapeField(doc.ModelUnitSystem.ToString())}");
        writer.WriteLine($"# exported_utc\t{DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture)}");
        writer.WriteLine("op\tguid\tname\tlayer\tobj_path\tmaterial_name\tmaterial_r\tmaterial_g\tmaterial_b\tmaterial_opacity\tmaterial_bitmap\txform\tgroup_key\tgroup_name\tmaterial_key");

        foreach (var item in objects)
        {
            writer.Write("upsert");
            writer.Write('\t');
            writer.Write(item.Id.ToString("D"));
            writer.Write('\t');
            writer.Write(EscapeField(item.Name));
            writer.Write('\t');
            writer.Write(EscapeField(item.Layer));
            writer.Write('\t');
            writer.Write(EscapeField(item.ObjPath));
            writer.Write('\t');
            writer.Write(EscapeField(item.Material.Name));
            writer.Write('\t');
            writer.Write(item.Material.Red.ToString(CultureInfo.InvariantCulture));
            writer.Write('\t');
            writer.Write(item.Material.Green.ToString(CultureInfo.InvariantCulture));
            writer.Write('\t');
            writer.Write(item.Material.Blue.ToString(CultureInfo.InvariantCulture));
            writer.Write('\t');
            writer.Write(item.Material.Opacity.ToString("R", CultureInfo.InvariantCulture));
            writer.Write('\t');
            writer.Write(EscapeField(item.Material.BitmapPath));
            writer.Write('\t');
            writer.Write(TransformCodec.ToManifestField(item.Transform));
            writer.Write('\t');
            writer.Write(EscapeField(item.GroupKey));
            writer.Write('\t');
            writer.Write(EscapeField(item.GroupName));
            writer.Write('\t');
            writer.WriteLine(EscapeField(item.Material.Key));
        }

        foreach (var deletedId in deletedObjects)
        {
            writer.Write("delete");
            writer.Write('\t');
            writer.WriteLine(deletedId.ToString("D"));
        }
    }

    private static string EscapeField(string value)
    {
        var field = string.IsNullOrWhiteSpace(value) ? "." : value;

        return field
            .Replace("\\", "\\\\", StringComparison.Ordinal)
            .Replace("\t", "\\t", StringComparison.Ordinal)
            .Replace("\r", "\\r", StringComparison.Ordinal)
            .Replace("\n", "\\n", StringComparison.Ordinal);
    }
}

public static class SyncSnapshot
{
    public static Dictionary<Guid, string> Load(string path)
    {
        var snapshot = new Dictionary<Guid, string>();
        if (!File.Exists(path))
            return snapshot;

        foreach (var line in File.ReadLines(path))
        {
            if (string.IsNullOrWhiteSpace(line))
                continue;

            var tab = line.IndexOf('\t');
            if (tab <= 0)
                continue;

            if (!Guid.TryParse(line[..tab], out var id))
                continue;

            snapshot[id] = line[(tab + 1)..];
        }

        return snapshot;
    }

    public static void Save(string path, IReadOnlyDictionary<Guid, string> snapshot)
    {
        using var writer = new StreamWriter(path, false, System.Text.Encoding.UTF8);
        foreach (var item in snapshot.OrderBy(item => item.Key))
        {
            writer.Write(item.Key.ToString("D"));
            writer.Write('\t');
            writer.WriteLine(item.Value);
        }
    }
}

public static class ObjectSignature
{
    public static string Create(
        Guid exportId,
        RhinoObject rhinoObject,
        Transform transform,
        string layer,
        SyncMaterial material,
        string path,
        string groupKey,
        string groupName,
        IReadOnlyList<Mesh> meshes)
    {
        var bbox = rhinoObject.Geometry.GetBoundingBox(true);
        if (!transform.IsIdentity)
            bbox.Transform(transform);

        var culture = CultureInfo.InvariantCulture;

        return string.Join("|",
            "material-cache-v5",
            exportId.ToString("D"),
            path,
            rhinoObject.ObjectType.ToString(),
            rhinoObject.Name ?? "",
            layer,
            material.Name,
            material.Key,
            material.Red.ToString(culture),
            material.Green.ToString(culture),
            material.Blue.ToString(culture),
            material.Opacity.ToString("R", culture),
            material.BitmapPath,
            groupKey,
            groupName,
            MeshContentSignature.Create(meshes),
            bbox.Min.X.ToString("R", culture),
            bbox.Min.Y.ToString("R", culture),
            bbox.Min.Z.ToString("R", culture),
            bbox.Max.X.ToString("R", culture),
            bbox.Max.Y.ToString("R", culture),
            bbox.Max.Z.ToString("R", culture));
    }
}

public static class MeshContentSignature
{
    public static string Create(IReadOnlyList<Mesh> meshes)
    {
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);

        AddInt(hash, meshes.Count);
        foreach (var mesh in meshes)
        {
            AddInt(hash, mesh.Vertices.Count);
            AddInt(hash, mesh.Faces.Count);
            AddInt(hash, mesh.TextureCoordinates.Count);

            for (var i = 0; i < mesh.Vertices.Count; i++)
            {
                var vertex = mesh.Vertices[i];
                AddDouble(hash, vertex.X);
                AddDouble(hash, vertex.Y);
                AddDouble(hash, vertex.Z);
            }

            foreach (var face in mesh.Faces)
            {
                AddInt(hash, face.A);
                AddInt(hash, face.B);
                AddInt(hash, face.C);
                AddInt(hash, face.IsTriangle ? -1 : face.D);
            }

            if (mesh.TextureCoordinates.Count == mesh.Vertices.Count)
            {
                for (var i = 0; i < mesh.TextureCoordinates.Count; i++)
                {
                    var textureCoordinate = mesh.TextureCoordinates[i];
                    AddDouble(hash, textureCoordinate.X);
                    AddDouble(hash, textureCoordinate.Y);
                }
            }
        }

        return Convert.ToHexString(hash.GetHashAndReset());
    }

    private static void AddInt(IncrementalHash hash, int value)
    {
        Span<byte> buffer = stackalloc byte[4];
        BinaryPrimitives.WriteInt32LittleEndian(buffer, value);
        hash.AppendData(buffer);
    }

    private static void AddDouble(IncrementalHash hash, double value)
    {
        Span<byte> buffer = stackalloc byte[8];
        BinaryPrimitives.WriteInt64LittleEndian(buffer, BitConverter.DoubleToInt64Bits(value));
        hash.AppendData(buffer);
    }
}

public static class SyncTextureCache
{
    public static SyncMaterial CacheMaterialBitmap(SyncDocumentCache cache, SyncMaterial material)
    {
        var cachedBitmapPath = CacheBitmap(cache, material.BitmapPath);
        if (string.Equals(cachedBitmapPath, material.BitmapPath, StringComparison.Ordinal))
            return material;

        return material with
        {
            BitmapPath = cachedBitmapPath,
            Key = MaterialContentKey.Create(material.Name, material.Red, material.Green, material.Blue, material.Opacity, cachedBitmapPath)
        };
    }

    private static string CacheBitmap(SyncDocumentCache cache, string bitmapPath)
    {
        if (string.IsNullOrWhiteSpace(bitmapPath) || !File.Exists(bitmapPath))
            return bitmapPath;

        try
        {
            var source = new FileInfo(bitmapPath);
            var key = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(
                string.Join("|",
                    Path.GetFullPath(bitmapPath).ToUpperInvariant(),
                    source.Length.ToString(CultureInfo.InvariantCulture),
                    source.LastWriteTimeUtc.Ticks.ToString(CultureInfo.InvariantCulture)))))[..24];
            var textureRoot = Path.Combine(cache.RootPath, "textures");
            Directory.CreateDirectory(textureRoot);

            var pngPath = Path.Combine(textureRoot, $"{key}.png");
            if (File.Exists(pngPath))
                return pngPath;

            using var image = System.Drawing.Image.FromFile(bitmapPath);
            image.Save(pngPath, System.Drawing.Imaging.ImageFormat.Png);
            return pngPath;
        }
        catch
        {
            try
            {
                var source = new FileInfo(bitmapPath);
                var key = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(
                    string.Join("|",
                        Path.GetFullPath(bitmapPath).ToUpperInvariant(),
                        source.Length.ToString(CultureInfo.InvariantCulture),
                        source.LastWriteTimeUtc.Ticks.ToString(CultureInfo.InvariantCulture)))))[..24];
                var textureRoot = Path.Combine(cache.RootPath, "textures");
                Directory.CreateDirectory(textureRoot);
                var extension = string.IsNullOrWhiteSpace(source.Extension) ? ".bitmap" : source.Extension;
                var copyPath = Path.Combine(textureRoot, $"{key}{extension}");
                if (!File.Exists(copyPath))
                    File.Copy(bitmapPath, copyPath, true);
                return copyPath;
            }
            catch
            {
                return bitmapPath;
            }
        }
    }
}

public static class TransformCodec
{
    public static string ToManifestField(Transform transform)
    {
        var culture = CultureInfo.InvariantCulture;
        var values = new[]
        {
            transform.M00, transform.M01, transform.M02, transform.M03,
            transform.M10, transform.M11, transform.M12, transform.M13,
            transform.M20, transform.M21, transform.M22, transform.M23,
            transform.M30, transform.M31, transform.M32, transform.M33
        };

        return string.Join(",", values.Select(value => value.ToString("R", culture)));
    }
}

public static class DeterministicGuid
{
    public static Guid FromString(string value)
    {
        var bytes = MD5.HashData(Encoding.UTF8.GetBytes(value));
        return new Guid(bytes);
    }
}

public static class MaterialExtractor
{
    public static Material? ResolveMaterial(
        RhinoDoc doc,
        RhinoObject rhinoObject,
        Material? parentMaterial = null,
        ComponentIndex? componentIndex = null)
    {
        if (componentIndex.HasValue)
        {
            var componentRenderMaterial = ResolveRenderMaterial(doc, rhinoObject, componentIndex.Value);
            var componentMaterialFromRender = ToBasicMaterial(componentRenderMaterial);
            if (componentMaterialFromRender != null)
                return componentMaterialFromRender;

            var componentMaterial = rhinoObject.GetMaterial(componentIndex.Value);
            if (componentMaterial != null)
                return componentMaterial;
        }

        if (rhinoObject.Attributes.MaterialSource == ObjectMaterialSource.MaterialFromParent && parentMaterial != null)
            return parentMaterial;

        var renderMaterial = ResolveRenderMaterial(doc, rhinoObject, null);
        var materialFromRender = ToBasicMaterial(renderMaterial);
        if (materialFromRender != null)
            return materialFromRender;

        var material = rhinoObject.GetMaterial(true);
        return material ?? parentMaterial;
    }

    public static SyncMaterial Extract(
        RhinoDoc doc,
        RhinoObject rhinoObject,
        Material? parentMaterial = null,
        ComponentIndex? componentIndex = null)
    {
        var material = ResolveMaterial(doc, rhinoObject, parentMaterial, componentIndex);
        if (material == null)
            return new SyncMaterial("", "", 230, 230, 230, 1.0, "");

        var diffuse = DisplayColor(material);
        var opacity = 1.0 - Math.Clamp(material.Transparency, 0.0, 1.0);
        var bitmapPath = GetBitmapPath(material);

        return new SyncMaterial(
            MaterialContentKey.Create(material.Name ?? "", diffuse.R, diffuse.G, diffuse.B, opacity, bitmapPath),
            material.Name ?? "",
            diffuse.R,
            diffuse.G,
            diffuse.B,
            opacity,
            bitmapPath);
    }

    private static string GetBitmapPath(Material material)
    {
        foreach (var texture in CandidateBitmapTextures(material))
        {
            if (texture == null || !texture.Enabled)
                continue;

            var path = texture.FileReference?.FullPath ?? texture.FileName ?? "";
            if (!string.IsNullOrWhiteSpace(path))
                return path;
        }

        return "";
    }

    private static IEnumerable<Texture?> CandidateBitmapTextures(Material material)
    {
        yield return material.GetBitmapTexture();
        yield return material.GetTexture(TextureType.Bitmap);
        yield return material.GetTexture(TextureType.Diffuse);
        yield return material.GetTexture(TextureType.PBR_BaseColor);

        if (material.IsPhysicallyBased)
        {
            var pbr = material.PhysicallyBased;
            yield return pbr.GetTexture(TextureType.PBR_BaseColor);
            foreach (var texture in pbr.GetTextures())
                yield return texture;
        }

        foreach (var texture in material.GetTextures())
            yield return texture;
    }

    private static System.Drawing.Color DisplayColor(Material material)
    {
        var diffuse = material.DiffuseColor;
        if (IsUsefulColor(diffuse))
            return diffuse;

        var emission = material.EmissionColor;
        if (IsUsefulColor(emission))
            return emission;

        if (material.IsPhysicallyBased)
        {
            var pbr = material.PhysicallyBased;

            var pbrEmission = ToSystemColor(pbr.Emission);
            if (IsUsefulColor(pbrEmission))
                return pbrEmission;

            var pbrBase = ToSystemColor(pbr.BaseColor);
            if (IsUsefulColor(pbrBase))
                return pbrBase;
        }

        var preview = material.PreviewColor;
        if (IsUsefulColor(preview))
            return preview;

        return diffuse;
    }

    private static System.Drawing.Color ToSystemColor(Rhino.Display.Color4f color)
    {
        return color.AsSystemColor();
    }

    private static bool IsUsefulColor(System.Drawing.Color color)
    {
        return color.R > 2 || color.G > 2 || color.B > 2;
    }

    private static RenderMaterial? ResolveRenderMaterial(RhinoDoc doc, RhinoObject rhinoObject, ComponentIndex? componentIndex)
    {
        if (componentIndex.HasValue)
        {
            var componentRenderMaterial = rhinoObject.GetRenderMaterial(componentIndex.Value);
            if (componentRenderMaterial != null)
                return componentRenderMaterial;
        }

        var attributes = rhinoObject.Attributes;

        if (attributes.MaterialSource == ObjectMaterialSource.MaterialFromLayer &&
            attributes.LayerIndex >= 0 &&
            attributes.LayerIndex < doc.Layers.Count)
        {
            var layerRenderMaterial = doc.Layers[attributes.LayerIndex].RenderMaterial;
            if (layerRenderMaterial != null)
                return layerRenderMaterial;
        }

        return rhinoObject.RenderMaterial ?? rhinoObject.GetMaterial(true)?.RenderMaterial;
    }

    private static Material? ToBasicMaterial(RenderMaterial? renderMaterial)
    {
        if (renderMaterial == null)
            return null;

        try
        {
            return renderMaterial.ToMaterial(RenderTexture.TextureGeneration.Allow);
        }
        catch
        {
            return null;
        }
    }
}

public static class MeshExtractor
{
    public static IReadOnlyList<SyncMeshObject> ExtractObjects(RhinoDoc doc, SyncDocumentCache cache, RhinoObject rhinoObject)
    {
        var output = new List<SyncMeshObject>();
        ExtractFromObject(
            doc,
            cache,
            rhinoObject,
            Transform.Identity,
            rhinoObject.Id.ToString("D"),
            rhinoObject.Name ?? "Object",
            GroupInfo.ForObject(doc, rhinoObject),
            null,
            output,
            0);

        return output;
    }

    private static void ExtractFromObject(
        RhinoDoc doc,
        SyncDocumentCache cache,
        RhinoObject rhinoObject,
        Transform transform,
        string path,
        string namePrefix,
        GroupInfo groupInfo,
        Material? parentMaterial,
        List<SyncMeshObject> output,
        int depth)
    {
        if (depth > 32)
            return;

        if (rhinoObject is InstanceObject instanceObject)
        {
            var blockGroupInfo = GroupInfo.ForBlockInstance(instanceObject);
            ExtractFromInstanceObject(doc, cache, instanceObject, transform, path, namePrefix, blockGroupInfo, parentMaterial, output, depth + 1);
            return;
        }

        if (TryExtractSubobjectMaterialMeshes(doc, cache, rhinoObject, transform, path, namePrefix, groupInfo, parentMaterial, output))
            return;

        var objectMeshes = new List<Mesh>();
        var renderMeshes = rhinoObject.GetMeshes(MeshType.Render);
        if (renderMeshes is { Length: > 0 })
        {
            AddValidMeshes(objectMeshes, renderMeshes, transform);
            AddSyncObject(doc, cache, rhinoObject, transform, path, namePrefix, groupInfo, parentMaterial, objectMeshes, output);
            return;
        }

        switch (rhinoObject.Geometry)
        {
            case Mesh mesh:
                AddValidMesh(objectMeshes, mesh, transform);
                break;

            case Brep brep:
                AddValidMeshes(objectMeshes, Mesh.CreateFromBrep(brep, MeshingParameters.Default), transform);
                break;

            case Extrusion extrusion:
                AddValidMeshes(objectMeshes, Mesh.CreateFromBrep(extrusion.ToBrep(), MeshingParameters.Default), transform);
                break;

            case Surface surface:
                AddValidMeshes(objectMeshes, Mesh.CreateFromBrep(surface.ToBrep(), MeshingParameters.Default), transform);
                break;

            case SubD subd:
            {
                // Match Rhino's normal SubD display quality in the exported render mesh.
                var subdMesh = Mesh.CreateFromSubD(
                    subd,
                    (int)SubDDisplayParameters.Density.DefaultDensity);
                if (subdMesh != null)
                    AddValidMesh(objectMeshes, subdMesh, transform);
                break;
            }

            case InstanceReferenceGeometry instanceReference:
                ExtractFromInstanceReference(doc, cache, instanceReference, transform, path, namePrefix, groupInfo, parentMaterial, output, depth + 1);
                return;
        }

        AddSyncObject(doc, cache, rhinoObject, transform, path, namePrefix, groupInfo, parentMaterial, objectMeshes, output);
    }

    private static void ExtractFromInstanceObject(
        RhinoDoc doc,
        SyncDocumentCache cache,
        InstanceObject instanceObject,
        Transform parentTransform,
        string path,
        string namePrefix,
        GroupInfo groupInfo,
        Material? parentMaterial,
        List<SyncMeshObject> output,
        int depth)
    {
        var instanceDefinition = instanceObject.InstanceDefinition;
        if (instanceDefinition == null || instanceDefinition.IsDeleted)
            return;

        var instanceMaterial = MaterialExtractor.ResolveMaterial(doc, instanceObject, parentMaterial);
        ExtractFromInstanceDefinition(
            doc,
            cache,
            instanceDefinition,
            parentTransform * instanceObject.InstanceXform,
            $"{path}/idef:{instanceDefinition.Id:D}",
            string.IsNullOrWhiteSpace(instanceObject.Name)
                ? $"{namePrefix}_{instanceDefinition.Name}"
                : instanceObject.Name,
            groupInfo,
            instanceMaterial,
            output,
            depth);
    }

    private static bool TryExtractSubobjectMaterialMeshes(
        RhinoDoc doc,
        SyncDocumentCache cache,
        RhinoObject rhinoObject,
        Transform transform,
        string path,
        string namePrefix,
        GroupInfo groupInfo,
        Material? parentMaterial,
        List<SyncMeshObject> output)
    {
        if (!rhinoObject.HasSubobjectMaterials || rhinoObject.Geometry is not Brep brep)
            return false;

        var exportedAny = false;
        foreach (var face in brep.Faces)
        {
            var faceBrep = face.DuplicateFace(false);
            if (faceBrep == null)
                continue;

            var meshes = Mesh.CreateFromBrep(faceBrep, MeshingParameters.Default);
            if (meshes == null || meshes.Length == 0)
                continue;

            var objectMeshes = new List<Mesh>();
            AddValidMeshes(objectMeshes, meshes, transform);
            if (objectMeshes.Count == 0)
                continue;

            var componentIndex = new ComponentIndex(ComponentIndexType.BrepFace, face.FaceIndex);
            AddSyncObject(
                doc,
                cache,
                rhinoObject,
                transform,
                $"{path}/face:{face.FaceIndex}",
                $"{namePrefix}_F{face.FaceIndex}",
                groupInfo,
                parentMaterial,
                objectMeshes,
                output,
                componentIndex);
            exportedAny = true;
        }

        return exportedAny;
    }

    private static void ExtractFromInstanceReference(
        RhinoDoc doc,
        SyncDocumentCache cache,
        InstanceReferenceGeometry instanceReference,
        Transform parentTransform,
        string path,
        string namePrefix,
        GroupInfo groupInfo,
        Material? parentMaterial,
        List<SyncMeshObject> output,
        int depth)
    {
        var instanceDefinition = doc.InstanceDefinitions.FindId(instanceReference.ParentIdefId);
        if (instanceDefinition == null || instanceDefinition.IsDeleted)
            return;

        ExtractFromInstanceDefinition(
            doc,
            cache,
            instanceDefinition,
            parentTransform * instanceReference.Xform,
            $"{path}/iref:{instanceReference.ParentIdefId:D}",
            $"{namePrefix}_{instanceDefinition.Name}",
            groupInfo,
            parentMaterial,
            output,
            depth);
    }

    private static void ExtractFromInstanceDefinition(
        RhinoDoc doc,
        SyncDocumentCache cache,
        InstanceDefinition instanceDefinition,
        Transform combinedTransform,
        string path,
        string namePrefix,
        GroupInfo groupInfo,
        Material? parentMaterial,
        List<SyncMeshObject> output,
        int depth)
    {
        var definitionObjects = instanceDefinition.GetObjects();
        if (definitionObjects == null)
            return;

        foreach (var definitionObject in definitionObjects)
        {
            if (definitionObject == null || definitionObject.IsDeleted)
                continue;

            var childPath = $"{path}/obj:{definitionObject.Id:D}";
            var childName = string.IsNullOrWhiteSpace(definitionObject.Name)
                ? $"{namePrefix}_{definitionObject.Id.ToString("N")[..8]}"
                : $"{namePrefix}_{definitionObject.Name}";

            ExtractFromObject(doc, cache, definitionObject, combinedTransform, childPath, childName, groupInfo, parentMaterial, output, depth);
        }
    }

    private static void AddSyncObject(
        RhinoDoc doc,
        SyncDocumentCache cache,
        RhinoObject rhinoObject,
        Transform transform,
        string path,
        string name,
        GroupInfo groupInfo,
        Material? parentMaterial,
        IReadOnlyList<Mesh> meshes,
        List<SyncMeshObject> output,
        ComponentIndex? materialComponent = null)
    {
        if (meshes.Count == 0)
            return;

        var id = rhinoObject.Id;
        if (!string.Equals(path, id.ToString("D"), StringComparison.Ordinal))
            id = DeterministicGuid.FromString(path);

        var layer = GetLayerPath(doc, rhinoObject);
        var material = SyncTextureCache.CacheMaterialBitmap(
            cache,
            MaterialExtractor.Extract(doc, rhinoObject, parentMaterial, materialComponent));
        var signature = ObjectSignature.Create(id, rhinoObject, transform, layer, material, path, groupInfo.Key, groupInfo.Name, meshes);

        output.Add(new SyncMeshObject(id, name, layer, material, meshes, groupInfo.Key, groupInfo.Name, signature));
    }

    private static string GetLayerPath(RhinoDoc doc, RhinoObject rhinoObject)
    {
        if (rhinoObject.Attributes.LayerIndex >= 0 &&
            rhinoObject.Attributes.LayerIndex < doc.Layers.Count)
        {
            return doc.Layers[rhinoObject.Attributes.LayerIndex].FullPath;
        }

        return "";
    }

    private static void AddValidMeshes(List<Mesh> output, IEnumerable<Mesh>? meshes, Transform transform)
    {
        if (meshes == null)
            return;

        foreach (var mesh in meshes)
            AddValidMesh(output, mesh, transform);
    }

    private static void AddValidMesh(List<Mesh> output, Mesh source, Transform transform)
    {
        if (!source.IsValid || source.Vertices.Count == 0 || source.Faces.Count == 0)
            return;

        var duplicate = source.DuplicateMesh();
        if (!transform.IsIdentity)
            duplicate.Transform(transform);

        duplicate.Normals.ComputeNormals();
        duplicate.Compact();
        output.Add(duplicate);
    }
}

public static class RhinoMaxMeshWriter
{
    public static void Write(string path, IReadOnlyList<Mesh> meshes, Guid id, string? name)
    {
        using var writer = new StreamWriter(path, false, System.Text.Encoding.UTF8);

        writer.WriteLine("# RhinoMaxSyncMeshV1");
        writer.WriteLine($"# rhino_guid {id:D}");
        writer.WriteLine($"# name {EscapeComment(name)}");

        var vertexOffset = 1;
        foreach (var mesh in meshes)
        {
            WriteMesh(writer, mesh, vertexOffset);
            vertexOffset += mesh.Vertices.Count;
        }
    }

    private static void WriteMesh(StreamWriter writer, Mesh mesh, int vertexOffset)
    {
        var culture = CultureInfo.InvariantCulture;

        for (var i = 0; i < mesh.Vertices.Count; i++)
        {
            var vertex = mesh.Vertices[i];
            writer.Write("v ");
            writer.Write(vertex.X.ToString("R", culture));
            writer.Write(' ');
            writer.Write(vertex.Y.ToString("R", culture));
            writer.Write(' ');
            writer.WriteLine(vertex.Z.ToString("R", culture));
        }

        var hasTextureCoordinates = mesh.TextureCoordinates.Count == mesh.Vertices.Count;
        if (hasTextureCoordinates)
        {
            for (var i = 0; i < mesh.TextureCoordinates.Count; i++)
            {
                var textureCoordinate = mesh.TextureCoordinates[i];
                writer.Write("vt ");
                writer.Write(textureCoordinate.X.ToString("R", culture));
                writer.Write(' ');
                writer.WriteLine(textureCoordinate.Y.ToString("R", culture));
            }
        }

        foreach (var face in mesh.Faces)
        {
            var a = vertexOffset + face.A;
            var b = vertexOffset + face.B;
            var c = vertexOffset + face.C;

            if (face.IsTriangle)
            {
                WriteFace(writer, hasTextureCoordinates, a, b, c);
            }
            else
            {
                var d = vertexOffset + face.D;
                WriteFace(writer, hasTextureCoordinates, a, b, c, d);
            }
        }
    }

    private static void WriteFace(StreamWriter writer, bool hasTextureCoordinates, params int[] indices)
    {
        writer.Write('f');

        foreach (var index in indices)
        {
            writer.Write(' ');
            writer.Write(index);
            if (hasTextureCoordinates)
            {
                writer.Write('/');
                writer.Write(index);
            }
        }

        writer.WriteLine();
    }

    private static string EscapeComment(string? value)
    {
        return (value ?? "")
            .Replace("\r", " ", StringComparison.Ordinal)
            .Replace("\n", " ", StringComparison.Ordinal);
    }
}
