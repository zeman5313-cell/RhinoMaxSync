using System.Net.Sockets;
using System.Text;

namespace RhinoMaxSync;

public sealed record MaxBridgeTarget(string Host, int Port, int? ProcessId, string SceneName, bool ExplicitSelection)
{
    private const string TargetFileHeader = "RhinoMaxSyncTargetV1";

    public static MaxBridgeTarget Load()
    {
        var fallback = new MaxBridgeTarget("127.0.0.1", 5025, null, "first Max window", false);
        var targetPath = Path.Combine(
            System.Environment.GetFolderPath(System.Environment.SpecialFolder.LocalApplicationData),
            "RhinoMaxSync",
            "selected-target-v1.tsv");

        if (!File.Exists(targetPath))
            return fallback;

        try
        {
            var fields = File.ReadLines(targetPath).FirstOrDefault()?.Split('\t');
            if (fields == null || fields.Length < 3 ||
                !string.Equals(fields[0], TargetFileHeader, StringComparison.Ordinal) ||
                !int.TryParse(fields[1], out var port) || port is < 1 or > 65535 ||
                !int.TryParse(fields[2], out var processId) || processId <= 0)
            {
                return fallback;
            }

            var sceneName = fields.Length >= 4 && !string.IsNullOrWhiteSpace(fields[3])
                ? fields[3]
                : $"Max PID {processId}";
            return new MaxBridgeTarget("127.0.0.1", port, processId, sceneName, true);
        }
        catch
        {
            return fallback;
        }
    }

    public bool Matches(MaxStatus status)
    {
        return !ProcessId.HasValue || status.ProcessId == ProcessId;
    }
}

public sealed class MaxBridgeClient
{
    private readonly string _host;
    private readonly int _port;

    public MaxBridgeClient(string host, int port)
    {
        _host = host;
        _port = port;
    }

    public bool SendSyncRequest(string manifestPath, TimeSpan timeout)
    {
        try
        {
            using var client = new TcpClient();
            var connectTask = client.ConnectAsync(_host, _port);

            if (!connectTask.Wait(timeout) || !client.Connected)
                return false;

            using var stream = client.GetStream();
            using var writer = new StreamWriter(stream, Encoding.UTF8, leaveOpen: false)
            {
                AutoFlush = true,
                NewLine = "\n"
            };

            using var reader = new StreamReader(stream, Encoding.UTF8, leaveOpen: true);
            client.ReceiveTimeout = (int)TimeSpan.FromMinutes(30).TotalMilliseconds;
            writer.WriteLine($"SYNC_ACK\t{manifestPath}");
            return string.Equals(reader.ReadLine(), "APPLIED", StringComparison.Ordinal);
        }
        catch
        {
            return false;
        }
    }

    public MaxStatus? QueryStatus(TimeSpan timeout, string? sourceId = null)
    {
        try
        {
            using var client = new TcpClient();
            var connectTask = client.ConnectAsync(_host, _port);

            if (!connectTask.Wait(timeout) || !client.Connected)
                return null;

            using var stream = client.GetStream();
            using var writer = new StreamWriter(stream, Encoding.UTF8, leaveOpen: true)
            {
                AutoFlush = true,
                NewLine = "\n"
            };
            using var reader = new StreamReader(stream, Encoding.UTF8, leaveOpen: false);

            writer.WriteLine(string.IsNullOrWhiteSpace(sourceId)
                ? "STATUS"
                : $"STATUS_SOURCE\t{sourceId}");
            var line = reader.ReadLine();
            if (string.IsNullOrWhiteSpace(line))
                return null;

            var parts = line.Split('\t');
            if (parts.Length < 2 || !string.Equals(parts[0], "STATUS", StringComparison.Ordinal))
                return null;

            var ids = new HashSet<Guid>();
            foreach (var part in parts[1].Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
            {
                if (Guid.TryParse(part, out var id))
                    ids.Add(id);
            }

            int? processId = null;
            if (parts.Length >= 3 && int.TryParse(parts[2], out var parsedProcessId))
                processId = parsedProcessId;

            var sceneName = parts.Length >= 4 ? parts[3] : "";
            return new MaxStatus(ids, processId, sceneName);
        }
        catch
        {
            return null;
        }
    }
}

public sealed record MaxStatus(IReadOnlySet<Guid> SyncedObjectIds, int? ProcessId, string SceneName);
