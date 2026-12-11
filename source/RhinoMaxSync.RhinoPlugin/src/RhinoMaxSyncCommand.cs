using Rhino;
using Rhino.Commands;

namespace RhinoMaxSync;

public sealed class RhinoMaxSyncCommand : Command
{
    public override string EnglishName => "RhinoMaxSync";

    protected override Result RunCommand(RhinoDoc doc, RunMode mode)
    {
        return PendingSyncCoordinator.Queue(doc);
    }
}

public static class SyncCommandRunner
{
    private static bool _awaitingMax;

    public static Result RunNow(
        RhinoDoc doc,
        MaxBridgeTarget target,
        string? overrideSourceId = null,
        string? overrideSourceLabel = null)
    {
        try
        {
            if (_awaitingMax)
            {
                RhinoApp.WriteLine("RhinoMaxSync: waiting for the previous 3ds Max import to finish.");
                return Result.Failure;
            }

            var client = new MaxBridgeClient(target.Host, target.Port);
            var status = client.QueryStatus(TimeSpan.FromMilliseconds(2500));

            if (status == null)
            {
                RhinoApp.WriteLine(
                    $"RhinoMaxSync: selected target '{target.SceneName}' is not available on {target.Host}:{target.Port}. Click 'Set as Rhino sync target' in the intended Max window.");
                return Result.Failure;
            }

            if (!target.Matches(status))
            {
                RhinoApp.WriteLine(
                    $"RhinoMaxSync: target validation failed for '{target.SceneName}'. Click 'Set as Rhino sync target' again in that Max window.");
                return Result.Failure;
            }

            var source = SyncDocumentCache.ForDocument(doc);
            var adoptedSource = source.LoadAdoptedSource();
            var hasOverride = !string.IsNullOrWhiteSpace(overrideSourceId);
            var effectiveSourceId = hasOverride
                ? overrideSourceId!
                : adoptedSource?.SourceId ?? source.SourceId;
            var effectiveSourceLabel = hasOverride
                ? (string.IsNullOrWhiteSpace(overrideSourceLabel) ? effectiveSourceId : overrideSourceLabel)
                : adoptedSource?.SourceLabel ?? source.SourceLabel;
            status = client.QueryStatus(TimeSpan.FromMilliseconds(2500), effectiveSourceId);
            if (status == null)
            {
                RhinoApp.WriteLine(
                    $"RhinoMaxSync: selected target '{target.SceneName}' did not return source-specific status for '{effectiveSourceLabel}'.");
                return Result.Failure;
            }

            var activeSceneName = string.IsNullOrWhiteSpace(status.SceneName) ? target.SceneName : status.SceneName;
            RhinoApp.WriteLine($"RhinoMaxSync: target Max scene '{activeSceneName}' on port {target.Port}.");
            if (!string.IsNullOrWhiteSpace(overrideSourceId) &&
                !string.Equals(overrideSourceId, source.SourceId, StringComparison.Ordinal))
            {
                RhinoApp.WriteLine($"RhinoMaxSync: source '{source.SourceLabel}' will overwrite Max source '{effectiveSourceLabel}' ({effectiveSourceId}).");
            }
            else if (adoptedSource != null &&
                     !string.Equals(adoptedSource.SourceId, source.SourceId, StringComparison.Ordinal))
            {
                RhinoApp.WriteLine($"RhinoMaxSync: source '{source.SourceLabel}' is linked to Max source '{effectiveSourceLabel}' ({effectiveSourceId}).");
            }
            else
            {
                RhinoApp.WriteLine($"RhinoMaxSync: source '{source.SourceLabel}' ({source.SourceId}).");
            }

            var forceFullSync = hasOverride;
            if (forceFullSync)
                RhinoApp.WriteLine("RhinoMaxSync: overwrite mode forces a full cleanup sync so stale Max objects from the replaced source can be removed.");

            var result = SyncExporter.ExportDocument(doc, status.SyncedObjectIds, effectiveSourceId, source.SourceLabel, forceFullSync);

            if (result.PersistentCacheHit)
            {
                RhinoApp.WriteLine(
                    $"RhinoMaxSync: persistent cache hit; this saved Rhino file and the Max scene are unchanged, so the full model scan was skipped. Manifest: {result.ManifestPath}");
            }
            else
            {
                RhinoApp.WriteLine(
                    $"RhinoMaxSync: {(result.FullSync ? "full" : "incremental")} sync exported {result.ExportedCount} changed objects, deleted {result.DeletedCount}, skipped {result.SkippedCount}. Manifest: {result.ManifestPath}");
            }

            var documentSerial = doc.RuntimeSerialNumber;
            _awaitingMax = true;
            _ = Task.Run(() =>
            {
                var applied = client.SendSyncRequest(result.ManifestPath, TimeSpan.FromMilliseconds(1200));
                RhinoApp.InvokeOnUiThread((Action)(() =>
                {
                    _awaitingMax = false;
                    if (!applied)
                    {
                        RhinoApp.WriteLine("RhinoMaxSync: Max did not confirm the import. Check the MaxScript Listener; the changes can be retried.");
                        return;
                    }

                    try
                    {
                        var confirmedDoc = RhinoDoc.FromRuntimeSerialNumber(documentSerial);
                        if (confirmedDoc != null &&
                            SyncDocumentCache.ForDocument(confirmedDoc).RootPath == source.RootPath)
                        {
                            if (hasOverride && !string.Equals(effectiveSourceId, source.SourceId, StringComparison.Ordinal))
                                source.SaveAdoptedSource(effectiveSourceId, source.SourceLabel);

                            result.Commit?.Invoke(confirmedDoc);
                        }
                        File.Delete(result.ManifestPath);
                        RhinoApp.WriteLine("RhinoMaxSync: 3ds Max confirmed the import.");
                    }
                    catch (Exception ex)
                    {
                        RhinoApp.WriteLine($"RhinoMaxSync: Max applied the import, but local finalization failed: {ex.Message}");
                    }
                }));
            });
            RhinoApp.WriteLine("RhinoMaxSync: waiting for 3ds Max to confirm the import.");

            return Result.Success;
        }
        catch (Exception ex)
        {
            RhinoApp.WriteLine($"RhinoMaxSync failed: {ex.Message}");
            return Result.Failure;
        }
    }
}

public static class PendingSyncCoordinator
{
    private const string PendingHeader = "RhinoMaxSyncPendingV1";
    private const string ConfirmationHeader = "RhinoMaxSyncConfirmV1";
    private static readonly TimeSpan RequestLifetime = TimeSpan.FromMinutes(10);
    private static PendingSyncRequest? _pendingRequest;
    private static DateTime _queuedUtc;
    private static bool _subscribed;

    public static Result Queue(RhinoDoc doc)
    {
        try
        {
            var source = SyncDocumentCache.ForDocument(doc);
            var adoptedSource = source.LoadAdoptedSource();
            var request = new PendingSyncRequest(
                Guid.NewGuid().ToString("N"),
                System.Diagnostics.Process.GetCurrentProcess().Id,
                doc.RuntimeSerialNumber,
                SanitizeField(doc.Name ?? "Untitled"),
                adoptedSource?.SourceId ?? source.SourceId,
                SanitizeField(source.SourceLabel));

            WritePendingRequest(request);
            TryDelete(ConfirmationPath);
            _pendingRequest = request;
            _queuedUtc = DateTime.UtcNow;

            if (!_subscribed)
            {
                RhinoApp.Idle += OnRhinoIdle;
                _subscribed = true;
            }

            RhinoApp.WriteLine(
                "RhinoMaxSync: waiting for a Max target. In the intended Max window, click 'Set target and sync'.");
            return Result.Success;
        }
        catch (Exception ex)
        {
            RhinoApp.WriteLine($"RhinoMaxSync: could not queue sync: {ex.Message}");
            return Result.Failure;
        }
    }

    private static void OnRhinoIdle(object? sender, EventArgs args)
    {
        var pending = _pendingRequest;
        if (pending == null)
            return;

        if (DateTime.UtcNow - _queuedUtc > RequestLifetime)
        {
            RhinoApp.WriteLine("RhinoMaxSync: pending sync expired. Run RhinoMaxSync again when ready.");
            ClearPending(pending.RequestId);
            return;
        }

        var currentDiskRequestId = ReadRequestId(PendingPath, PendingHeader);
        if (!string.IsNullOrWhiteSpace(currentDiskRequestId) &&
            !string.Equals(currentDiskRequestId, pending.RequestId, StringComparison.Ordinal))
        {
            RhinoApp.WriteLine("RhinoMaxSync: pending sync was replaced by a newer Rhino request.");
            ClearLocalPending();
            return;
        }

        var confirmation = ReadConfirmation();
        if (confirmation == null ||
            !string.Equals(confirmation.RequestId, pending.RequestId, StringComparison.Ordinal))
        {
            return;
        }

        var doc = RhinoDoc.FromRuntimeSerialNumber(pending.DocumentRuntimeSerialNumber);
        ClearPending(pending.RequestId);

        if (doc == null)
        {
            RhinoApp.WriteLine("RhinoMaxSync: the Rhino document for this pending sync is no longer open.");
            return;
        }

        RhinoApp.WriteLine($"RhinoMaxSync: Max target confirmed: '{confirmation.SceneName}'. Starting sync now.");
        var target = new MaxBridgeTarget(
            "127.0.0.1",
            confirmation.Port,
            confirmation.ProcessId,
            confirmation.SceneName,
            true);
        SyncCommandRunner.RunNow(doc, target, confirmation.OverrideSourceId, confirmation.OverrideSourceLabel);
    }

    private static void WritePendingRequest(PendingSyncRequest request)
    {
        Directory.CreateDirectory(StateRoot);
        var value = string.Join('\t',
            PendingHeader,
            request.RequestId,
            request.ProcessId.ToString(),
            request.DocumentRuntimeSerialNumber.ToString(),
            request.DocumentName,
            request.SourceId,
            request.SourceLabel);
        WriteAtomic(PendingPath, value + System.Environment.NewLine);
    }

    private static PendingSyncConfirmation? ReadConfirmation()
    {
        if (!File.Exists(ConfirmationPath))
            return null;

        try
        {
            var fields = File.ReadLines(ConfirmationPath).FirstOrDefault()?.Split('\t');
            if (fields == null || fields.Length < 5 ||
                !string.Equals(fields[0], ConfirmationHeader, StringComparison.Ordinal) ||
                !int.TryParse(fields[2], out var port) || port is < 1 or > 65535 ||
                !int.TryParse(fields[3], out var processId) || processId <= 0)
            {
                return null;
            }

            var overrideSourceId = fields.Length >= 6 ? fields[5] : "";
            var overrideSourceLabel = fields.Length >= 7 ? fields[6] : "";
            return new PendingSyncConfirmation(fields[1], port, processId, fields[4], overrideSourceId, overrideSourceLabel);
        }
        catch
        {
            return null;
        }
    }

    private static string? ReadRequestId(string path, string expectedHeader)
    {
        try
        {
            var fields = File.ReadLines(path).FirstOrDefault()?.Split('\t');
            return fields is { Length: >= 2 } && string.Equals(fields[0], expectedHeader, StringComparison.Ordinal)
                ? fields[1]
                : null;
        }
        catch
        {
            return null;
        }
    }

    private static void ClearPending(string requestId)
    {
        if (string.Equals(ReadRequestId(PendingPath, PendingHeader), requestId, StringComparison.Ordinal))
            TryDelete(PendingPath);
        if (string.Equals(ReadRequestId(ConfirmationPath, ConfirmationHeader), requestId, StringComparison.Ordinal))
            TryDelete(ConfirmationPath);
        ClearLocalPending();
    }

    private static void ClearLocalPending()
    {
        _pendingRequest = null;
        if (_subscribed)
        {
            RhinoApp.Idle -= OnRhinoIdle;
            _subscribed = false;
        }
    }

    private static void WriteAtomic(string path, string value)
    {
        var temporaryPath = path + ".tmp";
        File.WriteAllText(temporaryPath, value, System.Text.Encoding.UTF8);
        File.Move(temporaryPath, path, true);
    }

    private static void TryDelete(string path)
    {
        try
        {
            if (File.Exists(path))
                File.Delete(path);
        }
        catch
        {
        }
    }

    private static string SanitizeField(string value)
    {
        return value.Replace('\t', ' ').Replace('\r', ' ').Replace('\n', ' ');
    }

    private static string StateRoot => Path.Combine(
        System.Environment.GetFolderPath(System.Environment.SpecialFolder.LocalApplicationData),
        "RhinoMaxSync");

    private static string PendingPath => Path.Combine(StateRoot, "pending-sync-v1.tsv");

    private static string ConfirmationPath => Path.Combine(StateRoot, "confirmed-sync-v1.tsv");
}

public sealed record PendingSyncRequest(
    string RequestId,
    int ProcessId,
    uint DocumentRuntimeSerialNumber,
    string DocumentName,
    string SourceId,
    string SourceLabel);

public sealed record PendingSyncConfirmation(
    string RequestId,
    int Port,
    int ProcessId,
    string SceneName,
    string OverrideSourceId,
    string OverrideSourceLabel);
