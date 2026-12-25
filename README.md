# RhinoMaxSync v0.2.0

本版更新 MAX 2025 端，原有 v0.1.0 Rhino 插件无需替换。沿用文本缓存，用 C# 直接构建网格、UV 和隐藏边，不合并对象。升级前备份现有脚本和工程，关闭两个软件，按下文安装 MAX 端。监听器显示 `v0.2.0 FastMesh loaded` 表示加速已启用；加载失败时使用旧版导入路径。每 50 个操作及大网格导入前记录序号、图层、GUID 和累计耗时。进度百分比仍按操作数计算。

重新编译加速模块（在解压根目录用 Windows PowerShell，需本机 MAX 2025）：

```powershell
& "$env:windir\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:library /optimize+ "/reference:$env:ProgramFiles\Autodesk\3ds Max 2025\Autodesk.Max.dll" /out:source\max\RmsFast020.dll source\max\FastMesh.cs
```

RhinoMaxSync 是一个将 Rhino 模型同步到 Autodesk 3ds Max 2025 的 Windows 插件。Rhino 端导出网格和材质信息，MAX 端通过 MAXScript 导入和更新对应来源的对象。

## 安装

适用于 Windows。需要自行安装 Rhino 和 3ds Max 2025，本包不包含宿主软件或商业渲染器。项目原以 Rhino 8 为目标编译，当前修复版已在 Rhino 9 中验证加载，未对 Rhino 8 和 Rhino 9 的所有版本做完整回归。

1. 将 ZIP 解压到固定目录。保存工程并退出两款软件。已有插件时，先备份，再确认 Rhino 通过哪个路径加载旧 RHP；同一插件可能有系统级和用户级注册，不能只复制到一个新目录就假设旧版已替换。
2. 在解压目录中运行以下命令。默认示例只写当前用户的 MAX 2025 配置，不需要管理员权限：

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tools\Install-RhinoMaxSync.ps1 -SkipProgramFiles
   ```

   如需要在 MAX 安装目录部署，使用管理员 PowerShell，去掉 `-SkipProgramFiles`，并按实际位置传入 `-MaxInstallRoot`。旧系统级 MAX 桥接脚本存在时，应升级同一份系统级脚本，以免继续加载旧版。
3. 打开 Rhino，用 `PluginManager` 安装 `plugin\RhinoMaxSync.rhp`。保留同目录的 DLL 和 deps.json，不要移动已注册的插件。安装脚本只部署 MAX 端，不自动注册 Rhino 插件。
4. 打开 MAX 2025。若工具栏没有按钮，从自定义界面添加 Rhino 同步插件的宏。先用测试文件验证，再同步正式场景。

## 使用

在 Rhino 运行 `RhinoMaxSync`，再到目标 MAX 窗口选择对应来源并点「同步」。只有 Rhino 命令栏显示 `3ds Max confirmed the import` 才代表 MAX 返回了导入成功。MAXScript Listener 会记录导入或失败细节。

升级后，旧版未确认的快照不会作为新版的同步基准，第一次可能进行全量导入。请先在 MAX 场景副本上测试。「覆盖」会替换选定的同步来源；「取消」会删除该来源的同步对象，普通更新不需要使用这两个按钮。

桥接端在本机回环地址监听（默认从 5025 开始选端口），协议没有身份验证。仅在受信任的本机环境使用，不要转发到外部网络。

## 构建

安装支持 `net7.0-windows` 的 .NET SDK（如 .NET 8 SDK），并能访问 nuget.org。项目固定使用 RhinoCommon `8.32.26160.13001`，包内不分发 RhinoCommon DLL。

```powershell
dotnet build .\source\RhinoMaxSync.RhinoPlugin\RhinoMaxSync.RhinoPlugin.csproj -c Release
```

构建产物位于项目的 `bin\Release\net7.0-windows`。使用 RHP、DLL 和 deps.json 更新 `plugin` 目录；调试时可另外保留本机构建的 PDB。MAX 源码位于 `source\max`，改动之后重新执行安装脚本。

## 此快照的修复与验证

- MAX 确认导入后，Rhino 才写入新版快照；失败时可以重试。MAX 日志会记录具体异常。
- 导入中不会因再次点击 MAX 工具栏按钮而重载监听器。纯数字图层名称按字符串读取。
- 已验证原修复版在 Rhino 9 加载成功，并在独立 MAX 2025 场景中验证网格、材质和数字图层导入及失败回执。未验证所有项目模型、第三方材质、贴图类型和 MAX 手工材质更新规则。

## 许可证与发布

RhinoMaxSync 采用 [MIT 许可证](LICENSE)，版权归 ZEMAN（2026）。Rhino、3ds Max 及其第三方组件不受本项目许可证授权。

源码和安装脚本可作为 GitHub 仓库文件；预编译插件建议随 GitHub Release ZIP 分发。发布时请保留 `LICENSE`。本包不包含私有模型、贴图、缓存或本地日志。
