/*
RhinoMaxBridge.ms
3ds Max 2025 listener for RhinoMaxSync.

Usage in 3ds Max:
    fileIn @"C:\path\to\max\RhinoMaxBridge.ms"

The script starts the listener automatically on 127.0.0.1:5025.
To restart manually:
    RhinoMaxBridge.start requestedPort:5025
*/

global RhinoMaxBridge
global RhinoMaxSyncSourceRollout

struct RhinoMaxBridgeStruct
(
    listener = undefined,
    timer = undefined,
    polling = false,
    port = 5025,
    processId = 0,
    maxPort = 5040,
    softEdgeFaceLimit = 0,
    fastMesh = undefined,
    lastPump = 0,
    progressPumpEvery = 25000,
    syncManagerRows = #(),
    syncManagerPendingSourceId = "",
    syncManagerPendingLabel = "",
    syncManagerHasPending = false,
    syncManagerLastResult = false,

    fn log msg =
    (
        format "[RhinoMaxBridge] %\n" msg
    ),

    fn sceneLabel =
    (
        if maxFileName == "" then "Untitled" else maxFileName
    ),

    fn targetFilePath =
    (
        local environmentClass = dotNetClass "System.Environment"
        local specialFolderClass = dotNetClass "System.Environment+SpecialFolder"
        local localData = environmentClass.GetFolderPath specialFolderClass.LocalApplicationData
        localData + "\\RhinoMaxSync\\selected-target-v1.tsv"
    ),

    fn pendingSyncFilePath =
    (
        getFilenamePath (targetFilePath()) + "pending-sync-v1.tsv"
    ),

    fn confirmedSyncFilePath =
    (
        getFilenamePath (targetFilePath()) + "confirmed-sync-v1.tsv"
    ),

    fn selectedTargetFields =
    (
        local path = targetFilePath()
        if not doesFileExist path do return #()

        local stream = openFile path mode:"r" encoding:#utf8
        if stream == undefined do return #()
        local line = readLine stream
        close stream
        if line == undefined then #() else filterString line "\t"
    ),

    fn selectedTargetIsRunning =
    (
        local fields = selectedTargetFields()
        if fields.count < 3 or fields[1] != "RhinoMaxSyncTargetV1" do return false

        try
        (
            local selectedProcess = (dotNetClass "System.Diagnostics.Process").GetProcessById (fields[3] as integer)
            not selectedProcess.HasExited
        )
        catch
        (
            false
        )
    ),

    fn isSelectedTarget =
    (
        local fields = selectedTargetFields()
        fields.count >= 3 and
            fields[1] == "RhinoMaxSyncTargetV1" and
            (fields[2] as integer) == port and
            (fields[3] as integer) == processId
    ),

    fn selectTarget =
    (
        if listener == undefined do return false

        local path = targetFilePath()
        makeDir (getFilenamePath path) all:true
        local stream = createFile path encoding:#utf8
        if stream == undefined do return false

        local safeSceneName = substituteString (sceneLabel()) "\t" " "
        format "RhinoMaxSyncTargetV1\t%\t%\t%\n" port processId safeSceneName to:stream
        close stream
        log ("Selected target: " + safeSceneName + " on port " + (port as string))
        true
    ),

    fn pendingSyncFields =
    (
        local pendingPath = pendingSyncFilePath()
        if not doesFileExist pendingPath do return #()

        local pendingStream = openFile pendingPath mode:"r" encoding:#utf8
        if pendingStream == undefined do return #()
        local pendingLine = readLine pendingStream
        close pendingStream
        if pendingLine == undefined then #() else filterString pendingLine "\t"
    ),

    fn confirmPendingSync overrideSourceId overrideSourceLabel =
    (
        local fields = pendingSyncFields()
        if fields.count < 2 or fields[1] != "RhinoMaxSyncPendingV1" do return false

        local confirmationPath = confirmedSyncFilePath()
        local confirmationStream = createFile confirmationPath encoding:#utf8
        if confirmationStream == undefined do return false

        local safeSceneName = substituteString (sceneLabel()) "\t" " "
        local safeOverrideSourceId = if overrideSourceId == undefined then "" else substituteString overrideSourceId "\t" " "
        local safeOverrideSourceLabel = if overrideSourceLabel == undefined then "" else substituteString overrideSourceLabel "\t" " "
        format "RhinoMaxSyncConfirmV1\t%\t%\t%\t%\t%\t%\n" fields[2] port processId safeSceneName safeOverrideSourceId safeOverrideSourceLabel to:confirmationStream
        close confirmationStream
        log ("Confirmed pending Rhino sync for " + safeSceneName)
        true
    ),

    fn targetStatusText =
    (
        local result = "Not selected | port " + (port as string)
        if listener == undefined then
        (
            result = "Listener unavailable"
        )
        else
        (
            if doesFileExist (pendingSyncFilePath()) then
            (
                result = "Rhino sync waiting | port " + (port as string)
            )
            else
            (
                if isSelectedTarget() do result = "Selected target | port " + (port as string)
            )
        )
        result
    ),

    fn unescapeField value =
    (
        local backslashPlaceholder = "__RhinoMaxSyncBackslash__"
        local result = substituteString value "\\\\" backslashPlaceholder
        result = substituteString result "\\t" "\t"
        result = substituteString result "\\r" "\r"
        result = substituteString result "\\n" "\n"
        result = substituteString result backslashPlaceholder "\\"
        if result == "." then "" else result
    ),

    fn parseManifest manifestPath =
    (
        local rows = #()
        local mode = "incremental"
        local sourceId = ""
        local sourceLabel = ""

        if not doesFileExist manifestPath do
        (
            log ("Manifest not found: " + manifestPath)
            return undefined
        )

        local stream = openFile manifestPath mode:"r" encoding:#utf8
        if stream == undefined do return undefined

        while not eof stream do
        (
            local line = readLine stream
            if line != undefined and line.count > 0 do
            (
                local handled = false

                if ((substring line 1 6) == "# mode") do
                (
                    local modeFields = filterString line "\t"
                    if modeFields.count >= 2 do mode = modeFields[2]
                    handled = true
                )

                if (not handled) and ((substring line 1 11) == "# source_id") do
                (
                    local sourceFields = filterString line "\t"
                    if sourceFields.count >= 2 do sourceId = unescapeField sourceFields[2]
                    handled = true
                )

                if (not handled) and ((substring line 1 14) == "# source_label") do
                (
                    local labelFields = filterString line "\t"
                    if labelFields.count >= 2 do sourceLabel = unescapeField labelFields[2]
                    handled = true
                )

                if (not handled) and ((substring line 1 1) != "#") do
                (
                    local fields = filterString line "\t"
                    local rowHandled = false

                    if (fields.count >= 2) and (fields[1] == "delete") do
                    (
                        append rows #("delete", fields[2])
                        rowHandled = true
                    )

                    if (not rowHandled) and (fields.count >= 3) and (fields[1] == "xform") do
                    (
                        append rows #("xform", fields[2], fields[3])
                        rowHandled = true
                    )

                    if (not rowHandled) and (fields.count >= 5) and (fields[1] == "upsert") do
                    (
                        local materialName = if fields.count >= 6 then unescapeField fields[6] else ""
                        local materialR = if fields.count >= 7 then (fields[7] as integer) else 230
                        local materialG = if fields.count >= 8 then (fields[8] as integer) else 230
                        local materialB = if fields.count >= 9 then (fields[9] as integer) else 230
                        local materialOpacity = if fields.count >= 10 then (fields[10] as float) else 1.0
                        local materialBitmap = if fields.count >= 11 then unescapeField fields[11] else ""
                        local xformValue = if fields.count >= 12 then fields[12] else "1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1"
                        local groupKey = if fields.count >= 13 then unescapeField fields[13] else ""
                        local groupName = if fields.count >= 14 then unescapeField fields[14] else ""
                        local materialKey = if fields.count >= 15 then unescapeField fields[15] else ""

                        append rows #("upsert", fields[2], unescapeField fields[3], unescapeField fields[4], unescapeField fields[5], materialName, materialR, materialG, materialB, materialOpacity, materialBitmap, xformValue, groupKey, groupName, materialKey)
                        rowHandled = true
                    )

                    if (not rowHandled) and (fields.count >= 4) and (fields[1] != "guid") and (fields[1] != "op") do
                    (
                        local materialName = if fields.count >= 5 then unescapeField fields[5] else ""
                        local materialR = if fields.count >= 6 then (fields[6] as integer) else 230
                        local materialG = if fields.count >= 7 then (fields[7] as integer) else 230
                        local materialB = if fields.count >= 8 then (fields[8] as integer) else 230
                        local materialOpacity = if fields.count >= 9 then (fields[9] as float) else 1.0
                        local materialBitmap = if fields.count >= 10 then unescapeField fields[10] else ""

                        mode = "full"
                        append rows #("upsert", fields[1], unescapeField fields[2], unescapeField fields[3], unescapeField fields[4], materialName, materialR, materialG, materialB, materialOpacity, materialBitmap, "1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1", "", "", "")
                    )
                )
            )
        )

        close stream
        #(mode, rows, sourceId, sourceLabel)
    ),

    fn getRhinoGuid node =
    (
        local value = getUserProp node "RhinoGuid"
        if value == undefined then "" else value
    ),

    fn getRhinoSourceId node =
    (
        local value = getUserProp node "RhinoSourceId"
        if value == undefined then "" else value
    ),

    fn getRhinoSourceLabel node =
    (
        local value = getUserProp node "RhinoSourceLabel"
        if value == undefined then "" else value
    ),

    fn sourceMatchesNode node sourceId =
    (
        sourceId == "" or (getRhinoSourceId node) == sourceId
    ),

    fn nodesForGuid guid =
    (
        for obj in objects where (getRhinoGuid obj) == guid collect obj
    ),

    fn buildRhinoNodeIndex sourceId =
    (
        local keys = #()
        local values = #()

        for obj in objects do
        (
            local guid = getRhinoGuid obj
            if guid != "" and (sourceMatchesNode obj sourceId) do
            (
                local keyIndex = findItem keys guid
                if keyIndex == 0 then
                (
                    append keys guid
                    append values #(obj)
                )
                else
                (
                    append values[keyIndex] obj
                )
            )
        )

        #(keys, values)
    ),

    fn nodesForGuidInIndex guid nodeIndex =
    (
        if nodeIndex == undefined do return (nodesForGuid guid)

        local keyIndex = findItem nodeIndex[1] guid
        if keyIndex == 0 then #() else nodeIndex[2][keyIndex]
    ),

    fn syncedGuidCsv =
    (
        local guids = #()

        for obj in objects do
        (
            local guid = getRhinoGuid obj
            if guid != "" and (findItem guids guid) == 0 do append guids guid
        )

        local csv = ""
        for guidIndex = 1 to guids.count do
        (
            if guidIndex > 1 do csv += ","
            csv += guids[guidIndex]
        )

        csv
    ),

    fn syncedGuidCsvForSource sourceId =
    (
        local guids = #()

        for obj in objects do
        (
            local guid = getRhinoGuid obj
            if guid != "" and (sourceMatchesNode obj sourceId) and (findItem guids guid) == 0 do append guids guid
        )

        local csv = ""
        for guidIndex = 1 to guids.count do
        (
            if guidIndex > 1 do csv += ","
            csv += guids[guidIndex]
        )

        csv
    ),

    fn sourceSummaryText =
    (
        local ids = #()
        local labels = #()
        local counts = #()

        for obj in objects do
        (
            local guid = getRhinoGuid obj
            if guid != "" do
            (
                local sourceId = getRhinoSourceId obj
                local label = getRhinoSourceLabel obj
                if sourceId == "" do sourceId = "__legacy__"
                if label == "" do label = if sourceId == "__legacy__" then "旧版未绑定来源" else sourceId

                local index = findItem ids sourceId
                if index == 0 then
                (
                    append ids sourceId
                    append labels label
                    append counts 1
                )
                else
                (
                    counts[index] += 1
                )
            )
        )

        local text = ""
        for i = 1 to ids.count do
        (
            if i > 1 do text += "\n"
            text += labels[i] + "\t" + ids[i] + "\t" + (counts[i] as string)
        )
        text
    ),

    fn sourceNodeCount sourceId =
    (
        local count = 0
        for obj in objects do
        (
            if (getRhinoGuid obj) != "" and (getRhinoSourceId obj) == sourceId do count += 1
        )
        count
    ),

    fn legacySourceNodeCount =
    (
        local count = 0
        for obj in objects do
        (
            if (getRhinoGuid obj) != "" and (getRhinoSourceId obj) == "" do count += 1
        )
        count
    ),

    fn bindLegacyNodesToSource sourceId sourceLabel =
    (
        local count = 0
        for obj in objects do
        (
            if (getRhinoGuid obj) != "" and (getRhinoSourceId obj) == "" do
            (
                setUserProp obj "RhinoSourceId" sourceId
                setUserProp obj "RhinoSourceLabel" sourceLabel
                count += 1
            )
        )
        count
    ),

    fn sourceRowMatchesNode node sourceId =
    (
        if (getRhinoGuid node) == "" do return false

        if sourceId == "__legacy__" then
            (getRhinoSourceId node) == ""
        else
            (getRhinoSourceId node) == sourceId
    ),

    fn sourceNodeCountForRow sourceId =
    (
        local count = 0
        if sourceId == "" do return 0

        for obj in objects do
        (
            if sourceRowMatchesNode obj sourceId do count += 1
        )

        count
    ),

    fn deleteSyncedSourceByRow rowIndex =
    (
        if rowIndex > syncManagerRows.count or syncManagerRows[rowIndex][2] == "" do
        (
            messageBox "这一行没有可取消的 Rhino 同步来源。" title:"Rhino 同步插件"
            return false
        )

        local targetLabel = syncManagerRows[rowIndex][1]
        local targetSourceId = syncManagerRows[rowIndex][2]
        local targetNodes = #()

        for obj in objects do
        (
            if sourceRowMatchesNode obj targetSourceId do append targetNodes obj
        )

        if targetNodes.count == 0 do
        (
            messageBox "这个来源在当前 MAX 里已经没有同步对象了。" title:"Rhino 同步插件"
            return false
        )

        local shouldDelete = queryBox ("确定取消「" + targetLabel + "」这一路 Rhino 同步吗？\n\n将从当前 MAX 删除 " + (targetNodes.count as string) + " 个由该来源同步进来的对象；不会删除你手动创建的灯光、相机和非同步模型。") title:"Rhino 同步插件"
        if not shouldDelete do return false

        delete targetNodes
        try(RhinoMaxBridge.cleanupEmptyRhinoGroupHelpers())catch()
        try(RhinoMaxBridge.cleanupStaleRhinoSlateNodes())catch()
        log ("Cancelled Rhino sync source " + targetLabel + ", deleted " + (targetNodes.count as string) + " node(s).")
        syncManagerLastResult = true
        true
    ),

    fn prepareSyncManagerRows existingSources pendingSourceId pendingLabel hasPending =
    (
        syncManagerRows = #()
        syncManagerPendingSourceId = pendingSourceId
        syncManagerPendingLabel = pendingLabel
        syncManagerHasPending = hasPending
        syncManagerLastResult = false

        local pendingFound = false
        if existingSources != "" do
        (
            for lineText in (filterString existingSources "\n") do
            (
                local fields = filterString lineText "\t"
                if fields.count >= 1 do
                (
                    local label = fields[1]
                    local sourceId = if fields.count >= 2 then fields[2] else ""
                    local countText = if fields.count >= 3 then fields[3] else ""
                    append syncManagerRows #(label, sourceId, countText)
                    if hasPending and sourceId != "" and sourceId == pendingSourceId do pendingFound = true
                )
            )
        )

        if hasPending and pendingSourceId != "" and not pendingFound do
        (
            append syncManagerRows #(pendingLabel, pendingSourceId, "待同步")
        )

        if syncManagerRows.count == 0 do
        (
            append syncManagerRows #("当前 MAX 还没有 Rhino 同步来源。", "", "")
        )

        true
    ),

    fn syncManagerPendingText =
    (
        if syncManagerHasPending then
            ("待同步 Rhino 文件: " + syncManagerPendingLabel)
        else
            "待同步 Rhino 文件: 无，请先在 Rhino 中点击同步"
    ),

    fn syncManagerRowLabel rowIndex =
    (
        if rowIndex > syncManagerRows.count then
            ""
        else
        (
            local row = syncManagerRows[rowIndex]
            local text = row[1]
            if row[3] != "" do text += ("    对象数: " + row[3])
            text
        )
    ),

    fn syncManagerCanSyncRow rowIndex =
    (
        rowIndex <= syncManagerRows.count and
            syncManagerHasPending and
            syncManagerRows[rowIndex][2] != "" and
            syncManagerRows[rowIndex][2] == syncManagerPendingSourceId
    ),

    fn syncManagerCanOverwriteRow rowIndex =
    (
        rowIndex <= syncManagerRows.count and
            syncManagerHasPending and
            syncManagerRows[rowIndex][2] != "" and
            syncManagerRows[rowIndex][3] != "待同步"
    ),

    fn syncManagerCanCancelRow rowIndex =
    (
        rowIndex <= syncManagerRows.count and
            syncManagerRows[rowIndex][2] != "" and
            (sourceNodeCountForRow syncManagerRows[rowIndex][2]) > 0
    ),

    fn syncManagerConfirmRow rowIndex =
    (
        if not syncManagerHasPending do
        (
            messageBox "请先在 Rhino 文件中点击同步，然后回到此 MAX 点击对应文件后面的“同步”。" title:"Rhino 同步插件"
            return false
        )

        if rowIndex > syncManagerRows.count or syncManagerRows[rowIndex][2] != syncManagerPendingSourceId do
        (
            messageBox "这个文件不是当前待同步的 Rhino 文件，请点击待同步文件后面的“同步”。" title:"Rhino 同步插件"
            return false
        )

        syncManagerLastResult = confirmPendingSync "" ""
        if not syncManagerLastResult do
        (
            messageBox "没有找到有效的待同步请求，请先在 Rhino 里重新点击同步。" title:"Rhino 同步插件"
        )
        syncManagerLastResult
    ),

    fn syncManagerOverwriteRow rowIndex =
    (
        if not syncManagerHasPending do
        (
            messageBox "请先在 Rhino 文件中点击同步，然后回到此 MAX 点击要替换来源后面的“覆盖”。" title:"Rhino 同步插件"
            return false
        )

        if rowIndex > syncManagerRows.count or syncManagerRows[rowIndex][2] == "" do
        (
            messageBox "这一行没有可覆盖的 Rhino 来源。" title:"Rhino 同步插件"
            return false
        )

        local targetLabel = syncManagerRows[rowIndex][1]
        local targetSourceId = syncManagerRows[rowIndex][2]
        local shouldOverwrite = queryBox ("确定用当前待同步文件「" + syncManagerPendingLabel + "」覆盖 MAX 里的「" + targetLabel + "」吗？\n\n覆盖后，「" + targetLabel + "」这份来源会被当前 Rhino 文件接管；多出来的旧对象会按当前 Rhino 文件删除。") title:"Rhino 同步插件"
        if not shouldOverwrite do return false

        syncManagerLastResult = confirmPendingSync targetSourceId targetLabel
        if not syncManagerLastResult do
        (
            messageBox "没有找到有效的待同步请求，请先在 Rhino 里重新点击同步。" title:"Rhino 同步插件"
        )
        syncManagerLastResult
    ),

    fn syncManagerCancelRow rowIndex =
    (
        deleteSyncedSourceByRow rowIndex
    ),

    fn refreshSyncManagerRows allowLegacyPrompt =
    (
        local fields = pendingSyncFields()
        local hasPending = fields.count >= 2 and fields[1] == "RhinoMaxSyncPendingV1"
        local pendingLabel = if fields.count >= 7 then fields[7] else if fields.count >= 5 then fields[5] else ""
        if pendingLabel == "" do pendingLabel = "(unknown Rhino file)"
        local pendingSourceId = if fields.count >= 6 then fields[6] else ""
        local existingSources = sourceSummaryText()

        local legacyCount = legacySourceNodeCount()
        if allowLegacyPrompt and hasPending and pendingSourceId != "" and legacyCount > 0 and (sourceNodeCount pendingSourceId) == 0 do
        (
            local shouldBindLegacy = queryBox ("当前 MAX 有 " + (legacyCount as string) + " 个旧版未绑定来源的 Rhino 同步对象。\n\n如果这些对象就是「" + pendingLabel + "」之前同步进来的，请点“是”先绑定来源再同步。\n如果它们属于其他 Rhino 文件，请点“否”，本次只同步当前文件，不会删除这些旧对象。") title:"Rhino 同步插件"
            if shouldBindLegacy do
            (
                local boundCount = bindLegacyNodesToSource pendingSourceId pendingLabel
                log ("Bound " + (boundCount as string) + " legacy Rhino node(s) to source " + pendingLabel)
                existingSources = sourceSummaryText()
            )
        )

        prepareSyncManagerRows existingSources pendingSourceId pendingLabel hasPending
    ),

    fn showSyncManager =
    (
        if listener == undefined do
        (
            messageBox "RhinoMaxSync 监听器尚未启动，请重新打开 MAX。" title:"Rhino 同步插件"
            return false
        )

        selectTarget()

        refreshSyncManagerRows true

        try (destroyDialog RhinoMaxSyncSourceRollout) catch()
        rollout RhinoMaxSyncSourceRollout "Rhino 同步来源" width:700 height:330
        (
            label lblPending "" pos:[12,12] width:670 height:18
            groupBox grpSources "当前 MAX 已有同步来源" pos:[8,38] width:684 height:240

            label lblFile1 "" pos:[20,62] width:370 height:18
            button btnSync1 "同步" pos:[410,57] width:62 height:24
            button btnOverwrite1 "覆盖" pos:[485,57] width:62 height:24
            button btnCancel1 "取消" pos:[560,57] width:62 height:24
            label lblFile2 "" pos:[20,86] width:370 height:18
            button btnSync2 "同步" pos:[410,81] width:62 height:24
            button btnOverwrite2 "覆盖" pos:[485,81] width:62 height:24
            button btnCancel2 "取消" pos:[560,81] width:62 height:24
            label lblFile3 "" pos:[20,110] width:370 height:18
            button btnSync3 "同步" pos:[410,105] width:62 height:24
            button btnOverwrite3 "覆盖" pos:[485,105] width:62 height:24
            button btnCancel3 "取消" pos:[560,105] width:62 height:24
            label lblFile4 "" pos:[20,134] width:370 height:18
            button btnSync4 "同步" pos:[410,129] width:62 height:24
            button btnOverwrite4 "覆盖" pos:[485,129] width:62 height:24
            button btnCancel4 "取消" pos:[560,129] width:62 height:24
            label lblFile5 "" pos:[20,158] width:370 height:18
            button btnSync5 "同步" pos:[410,153] width:62 height:24
            button btnOverwrite5 "覆盖" pos:[485,153] width:62 height:24
            button btnCancel5 "取消" pos:[560,153] width:62 height:24
            label lblFile6 "" pos:[20,182] width:370 height:18
            button btnSync6 "同步" pos:[410,177] width:62 height:24
            button btnOverwrite6 "覆盖" pos:[485,177] width:62 height:24
            button btnCancel6 "取消" pos:[560,177] width:62 height:24
            label lblFile7 "" pos:[20,206] width:370 height:18
            button btnSync7 "同步" pos:[410,201] width:62 height:24
            button btnOverwrite7 "覆盖" pos:[485,201] width:62 height:24
            button btnCancel7 "取消" pos:[560,201] width:62 height:24
            label lblFile8 "" pos:[20,230] width:370 height:18
            button btnSync8 "同步" pos:[410,225] width:62 height:24
            button btnOverwrite8 "覆盖" pos:[485,225] width:62 height:24
            button btnCancel8 "取消" pos:[560,225] width:62 height:24
            label lblMore "" pos:[20,254] width:370 height:18

            button btnClose "关闭" pos:[605,292] width:70 height:26
            timer uiRefreshTimer interval:1000 active:true

            fn updateControls =
            (
                lblPending.text = RhinoMaxBridge.syncManagerPendingText()
                lblFile1.text = RhinoMaxBridge.syncManagerRowLabel 1
                btnSync1.enabled = RhinoMaxBridge.syncManagerCanSyncRow 1
                btnOverwrite1.enabled = RhinoMaxBridge.syncManagerCanOverwriteRow 1
                btnCancel1.enabled = RhinoMaxBridge.syncManagerCanCancelRow 1
                lblFile2.text = RhinoMaxBridge.syncManagerRowLabel 2
                btnSync2.enabled = RhinoMaxBridge.syncManagerCanSyncRow 2
                btnOverwrite2.enabled = RhinoMaxBridge.syncManagerCanOverwriteRow 2
                btnCancel2.enabled = RhinoMaxBridge.syncManagerCanCancelRow 2
                lblFile3.text = RhinoMaxBridge.syncManagerRowLabel 3
                btnSync3.enabled = RhinoMaxBridge.syncManagerCanSyncRow 3
                btnOverwrite3.enabled = RhinoMaxBridge.syncManagerCanOverwriteRow 3
                btnCancel3.enabled = RhinoMaxBridge.syncManagerCanCancelRow 3
                lblFile4.text = RhinoMaxBridge.syncManagerRowLabel 4
                btnSync4.enabled = RhinoMaxBridge.syncManagerCanSyncRow 4
                btnOverwrite4.enabled = RhinoMaxBridge.syncManagerCanOverwriteRow 4
                btnCancel4.enabled = RhinoMaxBridge.syncManagerCanCancelRow 4
                lblFile5.text = RhinoMaxBridge.syncManagerRowLabel 5
                btnSync5.enabled = RhinoMaxBridge.syncManagerCanSyncRow 5
                btnOverwrite5.enabled = RhinoMaxBridge.syncManagerCanOverwriteRow 5
                btnCancel5.enabled = RhinoMaxBridge.syncManagerCanCancelRow 5
                lblFile6.text = RhinoMaxBridge.syncManagerRowLabel 6
                btnSync6.enabled = RhinoMaxBridge.syncManagerCanSyncRow 6
                btnOverwrite6.enabled = RhinoMaxBridge.syncManagerCanOverwriteRow 6
                btnCancel6.enabled = RhinoMaxBridge.syncManagerCanCancelRow 6
                lblFile7.text = RhinoMaxBridge.syncManagerRowLabel 7
                btnSync7.enabled = RhinoMaxBridge.syncManagerCanSyncRow 7
                btnOverwrite7.enabled = RhinoMaxBridge.syncManagerCanOverwriteRow 7
                btnCancel7.enabled = RhinoMaxBridge.syncManagerCanCancelRow 7
                lblFile8.text = RhinoMaxBridge.syncManagerRowLabel 8
                btnSync8.enabled = RhinoMaxBridge.syncManagerCanSyncRow 8
                btnOverwrite8.enabled = RhinoMaxBridge.syncManagerCanOverwriteRow 8
                btnCancel8.enabled = RhinoMaxBridge.syncManagerCanCancelRow 8
                lblMore.text = if RhinoMaxBridge.syncManagerRows.count > 8 then ("还有 " + ((RhinoMaxBridge.syncManagerRows.count - 8) as string) + " 个来源未显示") else ""
            )

            on RhinoMaxSyncSourceRollout open do
            (
                RhinoMaxBridge.refreshSyncManagerRows false
                updateControls()
            )

            on uiRefreshTimer tick do
            (
                RhinoMaxBridge.refreshSyncManagerRows false
                updateControls()
            )

            on btnSync1 pressed do if RhinoMaxBridge.syncManagerConfirmRow 1 do destroyDialog RhinoMaxSyncSourceRollout
            on btnSync2 pressed do if RhinoMaxBridge.syncManagerConfirmRow 2 do destroyDialog RhinoMaxSyncSourceRollout
            on btnSync3 pressed do if RhinoMaxBridge.syncManagerConfirmRow 3 do destroyDialog RhinoMaxSyncSourceRollout
            on btnSync4 pressed do if RhinoMaxBridge.syncManagerConfirmRow 4 do destroyDialog RhinoMaxSyncSourceRollout
            on btnSync5 pressed do if RhinoMaxBridge.syncManagerConfirmRow 5 do destroyDialog RhinoMaxSyncSourceRollout
            on btnSync6 pressed do if RhinoMaxBridge.syncManagerConfirmRow 6 do destroyDialog RhinoMaxSyncSourceRollout
            on btnSync7 pressed do if RhinoMaxBridge.syncManagerConfirmRow 7 do destroyDialog RhinoMaxSyncSourceRollout
            on btnSync8 pressed do if RhinoMaxBridge.syncManagerConfirmRow 8 do destroyDialog RhinoMaxSyncSourceRollout
            on btnOverwrite1 pressed do if RhinoMaxBridge.syncManagerOverwriteRow 1 do destroyDialog RhinoMaxSyncSourceRollout
            on btnOverwrite2 pressed do if RhinoMaxBridge.syncManagerOverwriteRow 2 do destroyDialog RhinoMaxSyncSourceRollout
            on btnOverwrite3 pressed do if RhinoMaxBridge.syncManagerOverwriteRow 3 do destroyDialog RhinoMaxSyncSourceRollout
            on btnOverwrite4 pressed do if RhinoMaxBridge.syncManagerOverwriteRow 4 do destroyDialog RhinoMaxSyncSourceRollout
            on btnOverwrite5 pressed do if RhinoMaxBridge.syncManagerOverwriteRow 5 do destroyDialog RhinoMaxSyncSourceRollout
            on btnOverwrite6 pressed do if RhinoMaxBridge.syncManagerOverwriteRow 6 do destroyDialog RhinoMaxSyncSourceRollout
            on btnOverwrite7 pressed do if RhinoMaxBridge.syncManagerOverwriteRow 7 do destroyDialog RhinoMaxSyncSourceRollout
            on btnOverwrite8 pressed do if RhinoMaxBridge.syncManagerOverwriteRow 8 do destroyDialog RhinoMaxSyncSourceRollout
            on btnCancel1 pressed do if RhinoMaxBridge.syncManagerCancelRow 1 do destroyDialog RhinoMaxSyncSourceRollout
            on btnCancel2 pressed do if RhinoMaxBridge.syncManagerCancelRow 2 do destroyDialog RhinoMaxSyncSourceRollout
            on btnCancel3 pressed do if RhinoMaxBridge.syncManagerCancelRow 3 do destroyDialog RhinoMaxSyncSourceRollout
            on btnCancel4 pressed do if RhinoMaxBridge.syncManagerCancelRow 4 do destroyDialog RhinoMaxSyncSourceRollout
            on btnCancel5 pressed do if RhinoMaxBridge.syncManagerCancelRow 5 do destroyDialog RhinoMaxSyncSourceRollout
            on btnCancel6 pressed do if RhinoMaxBridge.syncManagerCancelRow 6 do destroyDialog RhinoMaxSyncSourceRollout
            on btnCancel7 pressed do if RhinoMaxBridge.syncManagerCancelRow 7 do destroyDialog RhinoMaxSyncSourceRollout
            on btnCancel8 pressed do if RhinoMaxBridge.syncManagerCancelRow 8 do destroyDialog RhinoMaxSyncSourceRollout
            on btnClose pressed do destroyDialog RhinoMaxSyncSourceRollout
        )

        createDialog RhinoMaxSyncSourceRollout modal:true style:#(#style_titlebar, #style_sysmenu, #style_toolwindow)
        syncManagerLastResult
    ),

    fn setNodeMetadata node guid sourceName layerName groupKey groupName sourceId sourceLabel preservedNodeName =
    (
        setUserProp node "RhinoGuid" guid
        setUserProp node "RhinoSourceName" sourceName
        setUserProp node "RhinoLayer" layerName
        setUserProp node "RhinoGroupKey" groupKey
        setUserProp node "RhinoGroupName" groupName
        setUserProp node "RhinoSourceId" sourceId
        setUserProp node "RhinoSourceLabel" sourceLabel

        if preservedNodeName != undefined and preservedNodeName != "" then
            node.name = preservedNodeName
        else
            node.name = uniqueName ("R8_" + (substring guid 1 8))
    ),

    fn cleanMaxLayerName rawName =
    (
        local result = if rawName == undefined or rawName == "" then "Rhino" else rawName
        result = substituteString result ":" "_"
        result = substituteString result "/" "_"
        result = substituteString result "\\" "_"
        result = substituteString result "*" "_"
        result = substituteString result "?" "_"
        result = substituteString result "\"" "_"
        result = substituteString result "<" "_"
        result = substituteString result ">" "_"
        result = substituteString result "|" "_"
        if result == "" then "Rhino" else result
    ),

    fn rhinoLayerPathParts layerName =
    (
        local parts = #()
        if layerName != undefined and layerName != "" do
        (
            local normalized = substituteString layerName "\\" "::"
            normalized = substituteString normalized "/" "::"
            local rawParts = filterString normalized ":"
            for rawPart in rawParts do
            (
                if rawPart != "" do append parts (cleanMaxLayerName rawPart)
            )
        )
        parts
    ),

    fn getOrCreateMaxLayer layerName =
    (
        local layerValue = undefined
        try(layerValue = LayerManager.getLayerFromName layerName)catch()
        if layerValue == undefined do
        (
            try(layerValue = LayerManager.newLayerFromName layerName)catch()
        )
        layerValue
    ),

    fn maxLayerForRhinoLayerPath layerName =
    (
        local parts = rhinoLayerPathParts layerName
        if parts.count == 0 do return undefined

        local parentLayer = undefined
        local layerValue = undefined
        for layerPart in parts do
        (
            layerValue = getOrCreateMaxLayer layerPart
            if layerValue != undefined and parentLayer != undefined do
            (
                try(layerValue.setParent parentLayer)catch()
            )
            if layerValue != undefined do parentLayer = layerValue
        )
        layerValue
    ),

    fn assignNodeToRhinoLayer node layerName =
    (
        if node == undefined or (classof layerName) != String or layerName == "" do return false

        local layerValue = maxLayerForRhinoLayerPath layerName
        if layerValue == undefined do return false

        try
        (
            layerValue.addNode node
            true
        )
        catch
        (
            false
        )
    ),

    fn assignNodesToRhinoLayers targetNodes =
    (
        local assigned = 0
        for targetNode in targetNodes do
        (
            local layerName = getUserPropVal targetNode "RhinoLayer" asString:true
            if assignNodeToRhinoLayer targetNode layerName do assigned += 1
        )
        assigned
    ),

    fn assignSyncedNodesToRhinoLayers sourceId =
    (
        local assigned = 0
        for obj in objects do
        (
            local guid = getRhinoGuid obj
            if guid != "" and sourceMatchesNode obj sourceId do
            (
                local layerName = getUserPropVal obj "RhinoLayer" asString:true
                if assignNodeToRhinoLayer obj layerName do assigned += 1
            )
        )
        assigned
    ),

    fn matrixFromRhinoField xformValue =
    (
        local values = filterString xformValue ","
        if values.count < 16 do return (matrix3 1)

        local m00 = values[1] as float
        local m01 = values[2] as float
        local m02 = values[3] as float
        local m03 = values[4] as float
        local m10 = values[5] as float
        local m11 = values[6] as float
        local m12 = values[7] as float
        local m13 = values[8] as float
        local m20 = values[9] as float
        local m21 = values[10] as float
        local m22 = values[11] as float
        local m23 = values[12] as float

        matrix3 [m00, m10, m20] [m01, m11, m21] [m02, m12, m22] [m03, m13, m23]
    ),

    fn applyNodeTransform guid xformValue =
    (
        local targetMatrix = matrixFromRhinoField xformValue
        local targetNodes = nodesForGuid guid

        for targetNode in targetNodes do
        (
            try(targetNode.transform = targetMatrix)catch()
        )

        targetNodes.count
    ),

    fn applyNodeTransformToNodes targetNodes xformValue =
    (
        local targetMatrix = matrixFromRhinoField xformValue

        for targetNode in targetNodes do
        (
            try(targetNode.transform = targetMatrix)catch()
        )

        targetNodes.count
    ),

    fn elapsedSecondsText startedAt =
    (
        (((timeStamp() - startedAt) / 1000.0) as string) + "s"
    ),

    fn pumpUi =
    (
        try(windows.processPostedMessages())catch()
    ),

    fn beginSyncProgress objectCount =
    (
        try(progressStart ("RhinoMaxSync: syncing " + (objectCount as string) + " object(s)"))catch()
        try(progressUpdate 0)catch()
        pumpUi()
    ),

    fn updateSyncProgress percent =
    (
        local now = timeStamp()
        if now >= lastPump and now - lastPump < 150 do return false
        lastPump = now
        local clamped = percent
        if clamped < 0 do clamped = 0
        if clamped > 100 do clamped = 100
        try(progressUpdate (clamped as integer))catch()
        pumpUi()
    ),

    fn endSyncProgress =
    (
        try(progressUpdate 100)catch()
        pumpUi()
        try(progressEnd())catch()
    ),

    fn beginFastSceneUpdates =
    (
        try(disableSceneRedraw())catch()
    ),

    fn endFastSceneUpdates =
    (
        try(enableSceneRedraw())catch()
        try(completeRedraw())catch()
    ),

    fn objectProgress objectIndex objectCount localPercent =
    (
        if objectCount <= 0 then
        (
            updateSyncProgress localPercent
        )
        else
        (
            local basePercent = 100.0 * (objectIndex - 1) / objectCount
            local objectPercent = 100.0 / objectCount
            updateSyncProgress (basePercent + objectPercent * localPercent / 100.0)
        )
    ),

    fn normalizedMaterialBitmapPath bitmapPath =
    (
        if bitmapPath == undefined then
            ""
        else
            substituteString bitmapPath "/" "\\"
    ),

    fn normalizedMaterialOpacity opacity =
    (
        local opacityValue = opacity as float
        if opacityValue > 1.0 then
            ((floor (opacityValue + 0.5)) as integer) as string
        else
            ((floor (opacityValue * 1000000.0 + 0.5)) as integer) as string
    ),

    fn materialSignature materialName r g b opacity bitmapPath =
    (
        materialName + "|" + (r as string) + "|" + (g as string) + "|" + (b as string) + "|" + (normalizedMaterialOpacity opacity) + "|" + (normalizedMaterialBitmapPath bitmapPath)
    ),

    fn materialContentCacheKey materialName r g b opacity bitmapPath =
    (
        "content:" + (materialSignature materialName r g b opacity bitmapPath)
    ),

    fn normalizedStoredMaterialSignature signatureValue =
    (
        if (classof signatureValue) != String or signatureValue == "" then
            ""
        else
        (
            local fields = filterString signatureValue "|"
            if fields.count >= 5 then
            (
                local bitmapField = if fields.count >= 6 then fields[6] else ""
                local opacityValue = try(fields[5] as float)catch(undefined)
                if opacityValue == undefined then "" else
                    fields[1] + "|" + fields[2] + "|" + fields[3] + "|" + fields[4] + "|" + (normalizedMaterialOpacity opacityValue) + "|" + (normalizedMaterialBitmapPath bitmapField)
            )
            else
                signatureValue
        )
    ),

    fn materialContentKeyFromStoredSignature signatureValue =
    (
        local normalizedSignature = normalizedStoredMaterialSignature signatureValue
        if normalizedSignature == "" then "" else "content:" + normalizedSignature
    ),

    fn materialCacheKey materialKey materialName r g b opacity bitmapPath =
    (
        if materialKey != "" then
            ("rhino:" + materialKey)
        else
            (materialContentCacheKey materialName r g b opacity bitmapPath)
    ),

    fn materialForKey materialKey materialIndex =
    (
        local keyIndex = findItem materialIndex[1] materialKey
        if keyIndex == 0 then undefined else materialIndex[2][keyIndex]
    ),

    fn rememberRhinoMaterial materialKey materialValue materialIndex =
    (
        if materialKey != "" and materialValue != undefined and (findItem materialIndex[1] materialKey) == 0 do
        (
            append materialIndex[1] materialKey
            append materialIndex[2] materialValue
        )
    ),

    fn isTrueUserProp value =
    (
        value == true or value == "true"
    ),

    fn findMaxMaterialByExactName materialName =
    (
        if materialName == undefined or materialName == "" do return undefined

        local foundMaterial = undefined

        try
        (
            for materialValue in sceneMaterials do
            (
                if foundMaterial == undefined and materialValue != undefined and materialValue.name == materialName do
                    foundMaterial = materialValue
            )
        )
        catch()

        if foundMaterial == undefined do
        (
            try
            (
                for slotIndex = 1 to meditMaterials.count do
                (
                    local slotMaterial = meditMaterials[slotIndex]
                    if foundMaterial == undefined and slotMaterial != undefined and slotMaterial.name == materialName do
                        foundMaterial = slotMaterial
                )
            )
            catch()
        )

        foundMaterial
    ),

    fn materialIsAssignedToManagedRhinoNode materialValue =
    (
        if materialValue == undefined do return false

        for obj in objects where obj.material == materialValue do
        (
            if isTrueUserProp (getUserProp obj "RhinoMaterialManaged") do return true
        )

        false
    ),

    fn materialDiffuseBitmapFilename materialValue =
    (
        local filenameValue = ""

        if materialValue != undefined do
        (
            local bitmapValue = undefined
            try(bitmapValue = materialValue.diffuseMap)catch()
            if bitmapValue == undefined do try(bitmapValue = getProperty materialValue #texmap_diffuse)catch()
            if bitmapValue == undefined do try(bitmapValue = getProperty materialValue #diffuse_texmap)catch()
            if bitmapValue == undefined do try(bitmapValue = getProperty materialValue #base_color_map)catch()
            if bitmapValue == undefined do try(bitmapValue = getProperty materialValue #baseColorMap)catch()
            if bitmapValue == undefined do try(bitmapValue = getProperty materialValue #base_color_texmap)catch()
            if bitmapValue != undefined do
            (
                try(filenameValue = bitmapValue.filename)catch()
            )
        )

        normalizedMaterialBitmapPath filenameValue
    ),

    fn materialNeedsRhinoBitmapRefresh materialValue bitmapPath =
    (
        if bitmapPath == undefined or bitmapPath == "" do return false
        local desired = normalizedMaterialBitmapPath bitmapPath
        local current = materialDiffuseBitmapFilename materialValue
        (current == "") or (current != desired) or (materialIsAssignedToManagedRhinoNode materialValue)
    ),

    fn materialNeedsRhinoRefresh materialValue bitmapPath =
    (
        if materialValue == undefined do return false

        (materialIsAssignedToManagedRhinoNode materialValue) or (materialNeedsRhinoBitmapRefresh materialValue bitmapPath)
    ),

    fn setMaterialPropertyIfPresent materialValue propertyName propertyValue =
    (
        local didSet = false

        try
        (
            if isProperty materialValue propertyName do
            (
                setProperty materialValue propertyName propertyValue
                didSet = true
            )
        )
        catch()

        didSet
    ),

    fn buildRhinoMaterialIndex =
    (
        local materialIndex = #(#(), #())

        for obj in objects where obj.material != undefined do
        (
            if isTrueUserProp (getUserProp obj "RhinoMaterialManaged") do
            (
                local materialKey = getUserProp obj "RhinoMaterialKey"
                local managedName = getUserProp obj "RhinoMaterialName"

                if managedName == undefined or obj.material.name == managedName then
                (
                    if materialKey == undefined or materialKey == "" do
                    (
                        local legacySignature = getUserProp obj "RhinoMaterialSignature"
                        if legacySignature != undefined and legacySignature != "" do materialKey = materialContentKeyFromStoredSignature legacySignature
                    )

                    if materialKey != undefined and materialKey != "" do
                        rememberRhinoMaterial materialKey obj.material materialIndex

                    local materialSignatureProp = getUserProp obj "RhinoMaterialSignature"
                    local materialContentKey = materialContentKeyFromStoredSignature materialSignatureProp
                    if materialContentKey != "" do
                        rememberRhinoMaterial materialContentKey obj.material materialIndex
                )
            )
        )

        materialIndex
    ),

    fn applyRhinoMaterialProperties materialValue r g b opacity bitmapPath =
    (
        if materialValue == undefined do return undefined

        try(materialValue.diffuse = color r g b)catch()
        try(materialValue.opacity = 100.0 * opacity)catch()

        if bitmapPath != undefined and bitmapPath != "" and doesFileExist bitmapPath then
        (
            local bitmapValue = undefined
            try(bitmapValue = materialValue.diffuseMap)catch()
            if bitmapValue == undefined or (classof bitmapValue) != Bitmaptexture do
                bitmapValue = Bitmaptexture()

            try(bitmapValue.filename = bitmapPath)catch()
            try(bitmapValue.name = getFilenameFile bitmapPath)catch()
            local assignedBitmap = false
            try
            (
                materialValue.diffuseMap = bitmapValue
                assignedBitmap = true
            )
            catch()
            assignedBitmap = (setMaterialPropertyIfPresent materialValue #diffuseMap bitmapValue) or assignedBitmap
            assignedBitmap = (setMaterialPropertyIfPresent materialValue #texmap_diffuse bitmapValue) or assignedBitmap
            assignedBitmap = (setMaterialPropertyIfPresent materialValue #diffuse_texmap bitmapValue) or assignedBitmap
            assignedBitmap = (setMaterialPropertyIfPresent materialValue #base_color_map bitmapValue) or assignedBitmap
            assignedBitmap = (setMaterialPropertyIfPresent materialValue #baseColorMap bitmapValue) or assignedBitmap
            assignedBitmap = (setMaterialPropertyIfPresent materialValue #base_color_texmap bitmapValue) or assignedBitmap

            setMaterialPropertyIfPresent materialValue #diffuseMapEnable true
            setMaterialPropertyIfPresent materialValue #texmap_diffuse_on true
            setMaterialPropertyIfPresent materialValue #diffuse_texmap_on true
            setMaterialPropertyIfPresent materialValue #base_color_map_on true
            setMaterialPropertyIfPresent materialValue #baseColorMapEnable true
            try(materialValue.mapEnables[2] = true)catch()
            try(showTextureMap materialValue true)catch()
            try(showTextureMap materialValue bitmapValue true)catch()
            log ("Applied Rhino bitmap to material '" + materialValue.name + "' (" + ((classof materialValue) as string) + ", assigned=" + (assignedBitmap as string) + "): " + bitmapPath)
        )
        else
        (
            if bitmapPath != undefined and bitmapPath != "" do log ("Rhino bitmap not found for material '" + materialValue.name + "': " + bitmapPath)
            try(materialValue.diffuseMapEnable = false)catch()
            try(materialValue.mapEnables[2] = false)catch()
        )

        materialValue
    ),

    fn createRhinoMaterial guid materialName r g b opacity bitmapPath =
    (
        local displayName = if materialName != "" then materialName else ("Rhino_" + (substring guid 1 8))
        local materialValue = standardMaterial name:displayName
        materialValue.name = displayName
        applyRhinoMaterialProperties materialValue r g b opacity bitmapPath
    ),

    fn isRhinoGeneratedMaterial materialValue =
    (
        materialValue != undefined and matchPattern materialValue.name pattern:"R8Mat_*" ignoreCase:true
    ),

    fn normalizeRhinoMaterialName materialValue materialName =
    (
        if materialValue != undefined and materialName != undefined and materialName != "" do
        (
            if isRhinoGeneratedMaterial materialValue do
            (
                try(materialValue.name = materialName)catch()
            )
        )
        materialValue
    ),

    fn findPreservedMaxMaterial oldNodes =
    (
        local preserved = undefined

        for oldNode in oldNodes do
        (
            if preserved == undefined and oldNode.material != undefined do
            (
                local managed = getUserProp oldNode "RhinoMaterialManaged"
                local managedName = getUserProp oldNode "RhinoMaterialName"

                if managedName != undefined and oldNode.material.name != managedName do
                (
                    preserved = oldNode.material
                    log ("Keeping user-assigned Max material '" + preserved.name + "' on " + oldNode.name)
                )

                if preserved == undefined and not (isTrueUserProp managed) do
                (
                    preserved = oldNode.material
                    log ("Keeping user-assigned Max material '" + preserved.name + "' on " + oldNode.name)
                )
            )
        )

        preserved
    ),

    fn findExistingMaxMaterial oldNodes =
    (
        local preserved = undefined

        for oldNode in oldNodes do
        (
            if preserved == undefined and oldNode.material != undefined do preserved = oldNode.material
        )

        preserved
    ),

    fn copyPreservedModifiers oldNodes =
    (
        local modifierCopies = #()

        for oldNode in oldNodes do
        (
            if modifierCopies.count == 0 and oldNode.modifiers.count > 0 do
            (
                for modifierIndex = oldNode.modifiers.count to 1 by -1 do
                (
                    try(append modifierCopies (copy oldNode.modifiers[modifierIndex]))catch()
                )
            )
        )

        modifierCopies
    ),

    fn isRhinoGroupHelperNode node =
    (
        node != undefined and isValidNode node and (getUserProp node "RhinoGroupHelper") == "true"
    ),

    fn isUserMaxParentNode node =
    (
        node != undefined and isValidNode node and not (isRhinoGroupHelperNode node)
    ),

    fn findPreservedMaxParent oldNodes =
    (
        local preservedParent = undefined

        for oldNode in oldNodes do
        (
            if preservedParent == undefined and isValidNode oldNode do
            (
                local parentNode = oldNode.parent
                if isUserMaxParentNode parentNode do preservedParent = parentNode
            )
        )

        preservedParent
    ),

    fn keepUserMaxParent node =
    (
        isValidNode node and isUserMaxParentNode node.parent
    ),

    fn applyPreservedModifiers node modifierCopies =
    (
        for modifierValue in modifierCopies do
        (
            try(addModifier node modifierValue)catch()
        )
    ),

    fn maxSyncObjectCount =
    (
        local count = 0
        for obj in objects where (getRhinoGuid obj) != "" do count += 1
        count
    ),

    fn safeNodeName value =
    (
        local result = value
        result = substituteString result ":" "_"
        result = substituteString result "/" "_"
        result = substituteString result "\\" "_"
        result = substituteString result "." "_"
        result = substituteString result " " "_"
        if result == "" then "RhinoGroup" else result
    ),

    fn groupHelperForKey groupKey groupName =
    (
        local helperNode = undefined

        for obj in objects do
        (
            if helperNode == undefined do
            (
                local isHelper = getUserProp obj "RhinoGroupHelper"
                local key = getUserProp obj "RhinoGroupKey"
                if isHelper == "true" and key == groupKey do helperNode = obj
            )
        )

        if helperNode == undefined do
        (
            local helperName = if groupName != "" then groupName else groupKey
            helperNode = Dummy name:(uniqueName ("R8Group_" + safeNodeName helperName)) boxsize:[100,100,100]
            setUserProp helperNode "RhinoGroupHelper" "true"
            setUserProp helperNode "RhinoGroupKey" groupKey
            setUserProp helperNode "RhinoGroupName" groupName
            helperNode.transform = matrix3 1
        )

        helperNode
    ),

    fn buildGroupHelperIndex =
    (
        local keys = #()
        local helpers = #()

        for obj in objects do
        (
            local isHelper = getUserProp obj "RhinoGroupHelper"
            if isHelper == "true" do
            (
                local key = getUserProp obj "RhinoGroupKey"
                if key != undefined and key != "" and (findItem keys key) == 0 do
                (
                    append keys key
                    append helpers obj
                )
            )
        )

        #(keys, helpers)
    ),

    fn groupHelperForKeyInIndex groupKey groupName helperIndex =
    (
        if helperIndex == undefined do return (groupHelperForKey groupKey groupName)

        local keyIndex = findItem helperIndex[1] groupKey
        local helperNode = if keyIndex == 0 then undefined else helperIndex[2][keyIndex]

        if helperNode == undefined do
        (
            local helperName = if groupName != "" then groupName else groupKey
            helperNode = Dummy name:(uniqueName ("R8Group_" + safeNodeName helperName)) boxsize:[100,100,100]
            setUserProp helperNode "RhinoGroupHelper" "true"
            setUserProp helperNode "RhinoGroupKey" groupKey
            setUserProp helperNode "RhinoGroupName" groupName
            helperNode.transform = matrix3 1

            append helperIndex[1] groupKey
            append helperIndex[2] helperNode
        )

        helperNode
    ),

    fn assignRhinoGroupParents =
    (
        local assigned = 0
        local helperIndex = buildGroupHelperIndex()

        for obj in objects do
        (
            local isHelper = getUserProp obj "RhinoGroupHelper"
            if (isHelper != "true") and (not (keepUserMaxParent obj)) do
            (
                local groupKey = getUserProp obj "RhinoGroupKey"
                if groupKey != undefined and groupKey != "" do
                (
                    local groupName = getUserProp obj "RhinoGroupName"
                    if groupName == undefined do groupName = groupKey
                    local helperNode = groupHelperForKeyInIndex groupKey groupName helperIndex
                    if obj.parent != helperNode do
                    (
                        try(obj.parent = helperNode)catch()
                        assigned += 1
                    )
                )
            )
        )

        assigned
    ),

    fn assignRhinoGroupParentsForNodes targetNodes =
    (
        local assigned = 0
        local helperIndex = buildGroupHelperIndex()

        for obj in targetNodes do
        (
            if isValidNode obj do
            (
                local isHelper = getUserProp obj "RhinoGroupHelper"
                if (isHelper != "true") and (not (keepUserMaxParent obj)) do
                (
                    local groupKey = getUserProp obj "RhinoGroupKey"
                    if groupKey != undefined and groupKey != "" do
                    (
                        local groupName = getUserProp obj "RhinoGroupName"
                        if groupName == undefined do groupName = groupKey
                        local helperNode = groupHelperForKeyInIndex groupKey groupName helperIndex
                        if obj.parent != helperNode do
                        (
                            try(obj.parent = helperNode)catch()
                            assigned += 1
                        )
                    )
                )
            )
        )

        assigned
    ),

    fn cleanupEmptyRhinoGroupHelpers =
    (
        local staleHelpers = #()

        for obj in objects do
        (
            local isHelper = getUserProp obj "RhinoGroupHelper"
            if isHelper == "true" do
            (
                if obj.children.count == 0 do append staleHelpers obj
            )
        )

        if staleHelpers.count > 0 do delete staleHelpers
    ),

    fn applyMaterial node preservedMaterial guid materialKey materialName r g b opacity bitmapPath materialIndex =
    (
        if preservedMaterial != undefined then
        (
            node.material = preservedMaterial
            setUserProp node "RhinoMaterialManaged" "false"
        )
        else
        (
            local cacheKey = materialCacheKey materialKey materialName r g b opacity bitmapPath
            local contentKey = materialContentCacheKey materialName r g b opacity bitmapPath
            local materialValue = materialForKey cacheKey materialIndex
            if materialValue == undefined do materialValue = materialForKey contentKey materialIndex
            local exactNameMaterial = undefined
            if materialValue == undefined do exactNameMaterial = findMaxMaterialByExactName materialName
            if materialValue == undefined and exactNameMaterial != undefined do materialValue = exactNameMaterial
            local shouldRefreshFromRhino = (exactNameMaterial == undefined) or (materialNeedsRhinoRefresh materialValue bitmapPath)
            if materialValue == undefined then
            (
                materialValue = createRhinoMaterial guid materialName r g b opacity bitmapPath
                shouldRefreshFromRhino = false
            )
            else
            (
                if shouldRefreshFromRhino do
                (
                    materialValue = applyRhinoMaterialProperties materialValue r g b opacity bitmapPath
                    if bitmapPath != undefined and bitmapPath != "" and (materialDiffuseBitmapFilename materialValue) == "" do
                    (
                        log ("Rhino bitmap could not be assigned to material '" + materialValue.name + "'; kept one material name to avoid duplicates.")
                    )
                )
            )

            materialValue = normalizeRhinoMaterialName materialValue materialName

            rememberRhinoMaterial cacheKey materialValue materialIndex
            rememberRhinoMaterial contentKey materialValue materialIndex

            node.material = materialValue
            setUserProp node "RhinoMaterialManaged" "true"
            setUserProp node "RhinoMaterialName" materialValue.name
            setUserProp node "RhinoMaterialSignature" (materialSignature materialName r g b opacity bitmapPath)
            setUserProp node "RhinoMaterialKey" cacheKey
            try(showTextureMap materialValue true)catch()
            try
            (
                if materialValue.diffuseMap != undefined do showTextureMap materialValue materialValue.diffuseMap true
            )
            catch()
        )
    ),

    fn consolidateManagedRhinoMaterials materialIndex =
    (
        local reassigned = 0
        local contentKeys = #()
        local contentMaterials = #()

        for obj in objects where obj.material != undefined do
        (
            if isTrueUserProp (getUserProp obj "RhinoMaterialManaged") do
            (
                local materialKey = getUserProp obj "RhinoMaterialKey"
                local managedName = getUserProp obj "RhinoMaterialName"

                if not (isRhinoGeneratedMaterial obj.material) and managedName != undefined and obj.material.name != managedName then
                (
                    setUserProp obj "RhinoMaterialManaged" "false"
                )
                else
                (
                    if materialKey == undefined or materialKey == "" do
                    (
                        local legacySignature = getUserProp obj "RhinoMaterialSignature"
                        if legacySignature != undefined and legacySignature != "" do materialKey = materialContentKeyFromStoredSignature legacySignature
                    )

                    local contentKey = ""
                    local materialSignatureProp = getUserProp obj "RhinoMaterialSignature"
                    contentKey = materialContentKeyFromStoredSignature materialSignatureProp

                    local sharedMaterial = undefined
                    if contentKey != "" do
                    (
                        local contentIndex = findItem contentKeys contentKey
                        if contentIndex == 0 then
                        (
                            append contentKeys contentKey
                            append contentMaterials obj.material
                            sharedMaterial = obj.material
                            rememberRhinoMaterial contentKey obj.material materialIndex
                        )
                        else
                        (
                            sharedMaterial = contentMaterials[contentIndex]
                            obj.material = sharedMaterial
                            if materialKey != undefined and materialKey != "" do rememberRhinoMaterial materialKey sharedMaterial materialIndex
                            rememberRhinoMaterial contentKey sharedMaterial materialIndex
                            reassigned += 1
                        )
                    )

                    if materialKey != undefined and materialKey != "" do
                    (
                        if sharedMaterial == undefined do sharedMaterial = materialForKey materialKey materialIndex
                        if sharedMaterial == undefined then
                        (
                            rememberRhinoMaterial materialKey obj.material materialIndex
                            if contentKey != "" do rememberRhinoMaterial contentKey obj.material materialIndex
                        )
                        else
                        (
                            if obj.material != sharedMaterial do
                            (
                                obj.material = sharedMaterial
                                rememberRhinoMaterial materialKey sharedMaterial materialIndex
                                if contentKey != "" do rememberRhinoMaterial contentKey sharedMaterial materialIndex
                                reassigned += 1
                            )
                        )
                    )
                )
            )
        )

        reassigned
    ),

    fn appendMaterialGraph materialValue values =
    (
        if materialValue != undefined and (findItem values materialValue) == 0 do
        (
            append values materialValue
            local textureCount = 0
            try(textureCount = getNumSubTexmaps materialValue)catch()

            for textureIndex = 1 to textureCount do
            (
                local textureValue = undefined
                try(textureValue = getSubTexmap materialValue textureIndex)catch()
                if textureValue != undefined do appendMaterialGraph textureValue values
            )
        )

        values
    ),

    fn rhinoMaterialStats =
    (
        local managedNodes = 0
        local keys = #()
        local materials = #()

        for obj in objects where obj.material != undefined do
        (
            if isTrueUserProp (getUserProp obj "RhinoMaterialManaged") do
            (
                managedNodes += 1
                local materialKey = getUserProp obj "RhinoMaterialKey"
                if materialKey != undefined and materialKey != "" and (findItem keys materialKey) == 0 do append keys materialKey
                if (findItem materials obj.material) == 0 do append materials obj.material
            )
        )

        "MATERIALS\t" + (managedNodes as string) + "\t" + (keys.count as string) + "\t" + (materials.count as string)
    ),

    fn rhinoMaterialDiagnostics =
    (
        local result = "MATERIAL_DIAG"

        for obj in objects where (getRhinoGuid obj) != "" do
        (
            local materialValue = obj.material
            local materialName = if materialValue == undefined then "" else materialValue.name
            local bitmapName = materialDiffuseBitmapFilename materialValue
            local managed = getUserProp obj "RhinoMaterialManaged"
            local rhinoMaterialName = getUserProp obj "RhinoMaterialName"
            result += "\t" + (obj.name as string) + "|" + materialName + "|" + bitmapName + "|" + (managed as string) + "|" + (rhinoMaterialName as string)
        )

        result
    ),

    fn cleanupRhinoNoBitmapMaterials =
    (
        local cleaned = 0

        for obj in objects where obj.material != undefined do
        (
            local materialName = obj.material.name
            local marker = findString materialName "_NoBitmap"
            if marker != undefined do
            (
                local baseName = substring materialName 1 (marker - 1)
                local replacement = findMaxMaterialByExactName baseName
                if replacement != undefined and replacement != obj.material then
                (
                    obj.material = replacement
                    setUserProp obj "RhinoMaterialName" replacement.name
                    cleaned += 1
                )
                else
                (
                    try(obj.material.name = baseName)catch()
                    setUserProp obj "RhinoMaterialName" obj.material.name
                    cleaned += 1
                )
            )
        )

        cleaned
    ),

    fn cleanupStaleRhinoSlateNodes =
    (
        local activeReferences = #()
        local staleReferences = #()
        local deletedNodes = 0

        for obj in objects where obj.material != undefined do appendMaterialGraph obj.material activeReferences

        for viewIndex = 1 to sme.GetNumViews() do
        (
            local slateView = sme.GetView viewIndex

            for nodeIndex = 1 to slateView.GetNumNodes() do
            (
                local slateNode = slateView.GetNode nodeIndex
                local nodeReference = undefined
                try(nodeReference = slateNode.reference)catch()

                if nodeReference != undefined and superclassof nodeReference == material and matchPattern nodeReference.name pattern:"R8Mat_*" ignoreCase:true do
                (
                    if (findItem activeReferences nodeReference) == 0 do appendMaterialGraph nodeReference staleReferences
                )
            )
        )

        for viewIndex = 1 to sme.GetNumViews() do
        (
            local slateView = sme.GetView viewIndex
            local nodesToDelete = #()

            for nodeIndex = 1 to slateView.GetNumNodes() do
            (
                local slateNode = slateView.GetNode nodeIndex
                local nodeReference = undefined
                try(nodeReference = slateNode.reference)catch()
                if nodeReference != undefined and (findItem staleReferences nodeReference) != 0 do append nodesToDelete slateNode
            )

            if nodesToDelete.count > 0 do
            (
                slateView.SetSelectedNodes nodesToDelete
                slateView.DeleteSelection()
                deletedNodes += nodesToDelete.count
            )
        )

        deletedNodes
    ),

    fn meshFaceVertexIndex token =
    (
        local parts = filterString token "/"
        if parts.count >= 1 then (parts[1] as integer) else undefined
    ),

    fn meshFaceTextureIndex token =
    (
        if (findString token "/") == undefined do return undefined

        local parts = filterString token "/"
        if parts.count >= 2 then (parts[2] as integer) else undefined
    ),

    fn readMeshFile meshPath objectIndex objectCount =
    (
        local verts = #()
        local tverts = #()
        local faces = #()
        local tvfaces = #()
        local hiddenEdges = #()

        if not doesFileExist meshPath do
        (
            log ("Mesh file not found: " + meshPath)
            return undefined
        )

        local stream = openFile meshPath mode:"r" encoding:#utf8
        if stream == undefined do return undefined

        local lineCount = 0
        while not eof stream do
        (
            local line = readLine stream
            lineCount += 1
            if line != undefined and line.count > 0 and (substring line 1 1) != "#" do
            (
                local fields = filterString line " "
                if fields.count >= 4 and fields[1] == "v" then
                (
                    append verts ([fields[2] as float, fields[3] as float, fields[4] as float])
                )
                else
                (
                    if fields.count >= 3 and fields[1] == "vt" then
                    (
                        append tverts ([fields[2] as float, fields[3] as float, 0.0])
                    )
                    else
                    (
                        if fields.count >= 4 and fields[1] == "f" do
                        (
                            local a = meshFaceVertexIndex fields[2]
                            local b = meshFaceVertexIndex fields[3]
                            local c = meshFaceVertexIndex fields[4]
                            local ta = meshFaceTextureIndex fields[2]
                            local tb = meshFaceTextureIndex fields[3]
                            local tc = meshFaceTextureIndex fields[4]
                            if ta == undefined do ta = a
                            if tb == undefined do tb = b
                            if tc == undefined do tc = c

                            if fields.count >= 5 then
                            (
                                local d = meshFaceVertexIndex fields[5]
                                local td = meshFaceTextureIndex fields[5]
                                if td == undefined do td = d
                                local firstFace = faces.count + 1
                                local secondFace = faces.count + 2

                                append faces [a, b, c]
                                append faces [a, c, d]
                                append tvfaces [ta, tb, tc]
                                append tvfaces [ta, tc, td]

                                append hiddenEdges #(firstFace, 3)
                                append hiddenEdges #(secondFace, 1)
                            )
                            else
                            (
                                append faces [a, b, c]
                                append tvfaces [ta, tb, tc]
                            )
                        )
                    )
                )
            )

            if (mod lineCount progressPumpEvery) == 0 do objectProgress objectIndex objectCount 25
        )

        close stream
        objectProgress objectIndex objectCount 35
        #(verts, tverts, faces, tvfaces, hiddenEdges)
    ),

    fn edgeKey a b =
    (
        if a < b then ((a as string) + "_" + (b as string)) else ((b as string) + "_" + (a as string))
    ),

    fn hideFaceEdge node faceIndex edgeIndex =
    (
        try(setEdgeVis node.mesh faceIndex edgeIndex false)catch()
    ),

    fn autoHideSoftInternalEdges node normalDotThreshold objectIndex objectCount =
    (
        local keys = #()
        local refs = #()
        local meshValue = node.mesh
        local faceCount = getNumFaces meshValue

        if softEdgeFaceLimit <= 0 do
        (
            objectProgress objectIndex objectCount 90
            return false
        )

        if faceCount > softEdgeFaceLimit do
        (
            log ("Skipping soft-edge scan for " + node.name + " (" + (faceCount as string) + " faces).")
            objectProgress objectIndex objectCount 90
            return false
        )

        for faceIndex = 1 to faceCount do
        (
            local face = getFace meshValue faceIndex
            local faceVerts = #(face.x as integer, face.y as integer, face.z as integer)
            local faceNormal = normalize (getFaceNormal meshValue faceIndex)

            for edgeIndex = 1 to 3 do
            (
                local a = faceVerts[edgeIndex]
                local b = if edgeIndex == 3 then faceVerts[1] else faceVerts[edgeIndex + 1]
                local key = edgeKey a b
                local existingIndex = findItem keys key

                if existingIndex == 0 then
                (
                    append keys key
                    append refs #(faceIndex, edgeIndex, faceNormal)
                )
                else
                (
                    local other = refs[existingIndex]
                    local otherFaceIndex = other[1]
                    local otherEdgeIndex = other[2]
                    local otherNormal = other[3]

                    if (dot faceNormal otherNormal) >= normalDotThreshold do
                    (
                        hideFaceEdge node faceIndex edgeIndex
                        hideFaceEdge node otherFaceIndex otherEdgeIndex
                    )
                )
            )

            if (mod faceIndex 2000) == 0 do
            (
                local softEdgePercent = 70.0 + 20.0 * faceIndex / faceCount
                objectProgress objectIndex objectCount softEdgePercent
            )
        )

        update node
        objectProgress objectIndex objectCount 90
    ),

    fn createLegacyMesh meshPath objectIndex objectCount =
    (
        local meshData = readMeshFile meshPath objectIndex objectCount
        if meshData == undefined do return undefined

        local verts = meshData[1]
        local tverts = meshData[2]
        local faces = meshData[3]
        local tvfaces = meshData[4]
        local hiddenEdges = meshData[5]

        if verts.count == 0 or faces.count == 0 do
        (
            log ("Empty mesh: " + meshPath)
            return undefined
        )

        local node = mesh vertices:verts faces:faces
        objectProgress objectIndex objectCount 50

        if tverts.count > 0 and tvfaces.count == faces.count do
        (
            setNumTVerts node.mesh tverts.count
            buildTVFaces node.mesh

            for textureVertexIndex = 1 to tverts.count do
            (
                setTVert node.mesh textureVertexIndex tverts[textureVertexIndex]
                if (mod textureVertexIndex progressPumpEvery) == 0 do objectProgress objectIndex objectCount 60
            )

            for textureFaceIndex = 1 to tvfaces.count do
            (
                setTVFace node.mesh textureFaceIndex tvfaces[textureFaceIndex]
                if (mod textureFaceIndex progressPumpEvery) == 0 do objectProgress objectIndex objectCount 68
            )
        )

        for edgeRef in hiddenEdges do
        (
            try(setEdgeVis node.mesh edgeRef[1] edgeRef[2] false)catch()
        )

        update node
        node
    ),

    fn createNodeForGuid guid sourceName layerName meshPath xformValue groupKey groupName sourceId sourceLabel preservedNodeName objectIndex objectCount =
    (
        local node = undefined
        if fastMesh == undefined then node = createLegacyMesh meshPath objectIndex objectCount
        else (
            node = mesh vertices:#() faces:#()
            try (
                local status = fastMesh.Fill node.handle meshPath
                if status != "OK" do throw status
                update node
            ) catch (
                delete node
                throw()
            )
        )
        if node == undefined do return undefined
        objectProgress objectIndex objectCount 70
        if softEdgeFaceLimit > 0 do autoHideSoftInternalEdges node 0.995 objectIndex objectCount
        setNodeMetadata node guid sourceName layerName groupKey groupName sourceId sourceLabel preservedNodeName
        assignNodeToRhinoLayer node layerName
        node.transform = matrixFromRhinoField xformValue
        try(node.isHidden = false)catch()
        try(node.isFrozen = false)catch()
        node
    ),

    fn deleteMissing incomingGuids sourceId =
    (
        local stale = #()

        for obj in objects do
        (
            local guid = getRhinoGuid obj
            if guid != "" and (sourceMatchesNode obj sourceId) and (findItem incomingGuids guid) == 0 do append stale obj
        )

        if stale.count > 0 do
        (
            log ("Deleting " + (stale.count as string) + " stale Max node(s).")
            delete stale
        )
    ),

    fn deleteNodesForGuid guid =
    (
        local oldNodes = nodesForGuid guid
        if oldNodes.count > 0 do
        (
            delete oldNodes
            log ("Deleted Rhino object " + guid)
        )
    ),

    fn syncManifest manifestPath =
    (
        local syncStartedAt = timeStamp()
        log ("Sync manifest: " + manifestPath)

        local parseStartedAt = timeStamp()
        local manifestData = parseManifest manifestPath
        if manifestData == undefined do return false
        local mode = manifestData[1]
        local rows = manifestData[2]
        local sourceId = if manifestData.count >= 3 then manifestData[3] else ""
        local sourceLabel = if manifestData.count >= 4 then manifestData[4] else ""
        local incomingGuids = #()
        local touchedNodes = #()
        local totalImported = 0
        local failedUpserts = 0
        local totalDeleted = 0
        local totalTransformed = 0
        local plannedUpserts = 0
        local plannedDeletes = 0
        local plannedTransforms = 0
        local objectIndex = 0

        for plannedRow in rows do
        (
            if plannedRow[1] == "delete" then plannedDeletes += 1 else
            (
                if plannedRow[1] == "xform" then plannedTransforms += 1 else plannedUpserts += 1
            )
        )

        log ("Mode: " + mode + ", operations: " + (rows.count as string))
        if sourceLabel != "" do log ("Source: " + sourceLabel + " [" + sourceId + "]")
        log ("Plan: upsert=" + (plannedUpserts as string) + ", xform=" + (plannedTransforms as string) + ", delete=" + (plannedDeletes as string))
        log ("Parsed manifest in " + elapsedSecondsText parseStartedAt)

        if mode == "incremental" and rows.count == 0 then
        (
            local existingLayeredCount = assignSyncedNodesToRhinoLayers sourceId
            if existingLayeredCount > 0 do log ("Assigned Rhino layers to " + (existingLayeredCount as string) + " existing node(s)")
            log ("No changes; skipped Max scene indexing in " + elapsedSecondsText syncStartedAt)
            return true
        )

        local indexStartedAt = timeStamp()
        local nodeIndex = buildRhinoNodeIndex sourceId
        log ("Indexed " + (nodeIndex[1].count as string) + " synced Rhino guid(s) in " + elapsedSecondsText indexStartedAt)

        local materialIndex = buildRhinoMaterialIndex()
        log ("Indexed " + (materialIndex[1].count as string) + " managed Rhino material(s)")

        beginSyncProgress rows.count
        beginFastSceneUpdates()

        try
        (
            local importStartedAt = timeStamp()
            undo off
            (
                for row in rows do
                (
                    objectIndex += 1
                    objectProgress objectIndex rows.count 5

                    local op = row[1]
                    local guid = row[2]

                    append incomingGuids guid

                    if op == "delete" then
                    (
                        local oldNodes = nodesForGuidInIndex guid nodeIndex
                        if oldNodes.count > 0 do
                        (
                            delete oldNodes
                            log ("Deleted Rhino object " + guid)
                        )
                        totalDeleted += 1
                        objectProgress objectIndex rows.count 100
                    )
                    else
                    (
                        if op == "xform" then
                        (
                            local targetNodes = nodesForGuidInIndex guid nodeIndex
                            totalTransformed += applyNodeTransformToNodes targetNodes row[3]
                            for targetNode in targetNodes do append touchedNodes targetNode
                            objectProgress objectIndex rows.count 100
                        )
                        else
                        (
                            local sourceName = row[3]
                            local layerName = row[4]
                            local meshPath = row[5]
                            local materialName = row[6]
                            local materialR = row[7]
                            local materialG = row[8]
                            local materialB = row[9]
                            local materialOpacity = row[10]
                            local materialBitmap = row[11]
                            local xformValue = row[12]
                            local groupKey = row[13]
                            local groupName = row[14]
                            local materialKey = row[15]

                            local oldNodes = nodesForGuidInIndex guid nodeIndex
                            local preservedMaterial = findPreservedMaxMaterial oldNodes
                            if preservedMaterial == undefined and materialKey == "" and materialName == "" do
                                preservedMaterial = findExistingMaxMaterial oldNodes
                            local preservedModifiers = copyPreservedModifiers oldNodes
                            local preservedNodeName = undefined
                            local preservedParent = findPreservedMaxParent oldNodes
                            if oldNodes.count > 0 do preservedNodeName = oldNodes[1].name

                            objectProgress objectIndex rows.count 10

                            if (mod objectIndex 50)==1 or (getFileSize meshPath)>5000000 do
                                log ("Import " + (objectIndex as string) + "/" + (rows.count as string) + " " + layerName + " " + guid + " elapsed " + elapsedSecondsText importStartedAt)
                            local imported = undefined
                            try
                            (
                                imported = createNodeForGuid guid sourceName layerName meshPath xformValue groupKey groupName sourceId sourceLabel preservedNodeName objectIndex rows.count
                            )
                            catch
                            (
                                log ("Failed to create Rhino object " + guid + ": " + getCurrentException())
                            )

                            if imported != undefined do
                            (
                                if oldNodes.count > 0 do delete oldNodes
                                if isUserMaxParentNode preservedParent do
                                (
                                    try(imported.parent = preservedParent)catch()
                                )
                                applyMaterial imported preservedMaterial guid materialKey materialName materialR materialG materialB materialOpacity materialBitmap materialIndex
                                applyPreservedModifiers imported preservedModifiers
                                objectProgress objectIndex rows.count 95
                                append touchedNodes imported
                                totalImported += 1
                            )
                            if imported == undefined do
                            (
                                failedUpserts += 1
                                log ("Skipped replacing Rhino object " + guid + "; kept existing Max node(s).")
                            )

                            objectProgress objectIndex rows.count 100
                        )
                    )
                )
            )

            log ("Applied manifest operations in " + elapsedSecondsText importStartedAt)

            local cleanupStartedAt = timeStamp()
            if mode == "full" and failedUpserts == 0 do
            (
                deleteMissing incomingGuids sourceId
                log ("Deleted stale full-sync nodes in " + elapsedSecondsText cleanupStartedAt)
            )

            local consolidatedMaterials = consolidateManagedRhinoMaterials materialIndex
            if consolidatedMaterials > 0 do log ("Consolidated " + (consolidatedMaterials as string) + " duplicate Rhino material assignment(s)")

            local cleanedNoBitmapMaterials = cleanupRhinoNoBitmapMaterials()
            if cleanedNoBitmapMaterials > 0 do log ("Cleaned " + (cleanedNoBitmapMaterials as string) + " Rhino NoBitmap material assignment(s)")

            local groupStartedAt = timeStamp()
            local groupedCount = if mode == "full" then assignRhinoGroupParents() else assignRhinoGroupParentsForNodes touchedNodes
            log ("Assigned Rhino group parents in " + elapsedSecondsText groupStartedAt)

            local layerStartedAt = timeStamp()
            local layeredCount = assignSyncedNodesToRhinoLayers sourceId
            log ("Assigned Rhino layers to " + (layeredCount as string) + " node(s) in " + elapsedSecondsText layerStartedAt)

            local helperCleanupStartedAt = timeStamp()
            cleanupEmptyRhinoGroupHelpers()
            log ("Cleaned empty group helpers in " + elapsedSecondsText helperCleanupStartedAt)

            local redrawStartedAt = timeStamp()
            endFastSceneUpdates()
            endSyncProgress()
            log ("Restored redraw/progress in " + elapsedSecondsText redrawStartedAt)

            log ("Scene synced Rhino nodes: " + ((maxSyncObjectCount()) as string))
            log ("Grouped Rhino nodes: " + (groupedCount as string))
            log ("Done in " + elapsedSecondsText syncStartedAt + ". Operations: " + (rows.count as string) + ", imported Max nodes: " + (totalImported as string) + ", transformed: " + (totalTransformed as string) + ", deleted: " + (totalDeleted as string))
            if failedUpserts > 0 do log ("Sync incomplete; failed object imports: " + (failedUpserts as string))
            failedUpserts == 0
        )
        catch
        (
            local failure = getCurrentException()
            endFastSceneUpdates()
            endSyncProgress()
            log ("Sync failed after " + elapsedSecondsText syncStartedAt + ": " + failure)
            false
        )
    ),

    fn handleLine line =
    (
        local fields = filterString line "\t"
        if fields.count >= 1 and fields[1] == "STATUS" then
        (
            "STATUS\t" + syncedGuidCsv() + "\t" + (processId as string) + "\t" + (sceneLabel())
        )
        else
        (
            if fields.count >= 2 and fields[1] == "STATUS_SOURCE" then
            (
                "STATUS\t" + syncedGuidCsvForSource fields[2] + "\t" + (processId as string) + "\t" + (sceneLabel())
            )
            else
            (
            if fields.count >= 1 and fields[1] == "MATERIALS" then
            (
                rhinoMaterialStats()
            )
            else
            (
                if fields.count >= 1 and fields[1] == "MATERIAL_DIAG" then
                (
                    rhinoMaterialDiagnostics()
                )
                else
                (
                if fields.count >= 1 and fields[1] == "CLEAN_SLATE" then
                (
                    "CLEANED\t" + (cleanupStaleRhinoSlateNodes() as string)
                )
                else
                (
                    if fields.count >= 2 and (fields[1] == "SYNC" or fields[1] == "SYNC_ACK") then
                    (
                        local applied = false
                        try(applied = syncManifest fields[2])catch(log ("Sync failed: " + (getCurrentException())))
                        if applied then (if fields[1] == "SYNC_ACK" then "APPLIED" else "OK") else "ERR"
                    )
                    else
                    (
                        log ("Unknown command: " + line)
                        "ERR"
                    )
                )
                )
            )
            )
        )
    ),

    fn pollListener sender args =
    (
        if listener == undefined or polling do return false
        polling = true
        local client = undefined

        try
        (
            while listener.Pending() do
            (
                client = listener.AcceptTcpClient()
                client.ReceiveTimeout = 3000
                local stream = client.GetStream()
                local reader = dotNetObject "System.IO.StreamReader" stream
                local writer = dotNetObject "System.IO.StreamWriter" stream
                local line = reader.ReadLine()

                if line != undefined do
                (
                    local response = handleLine line
                    if response != undefined do
                    (
                        writer.WriteLine response
                        writer.Flush()
                    )
                )

                writer.Close()
                reader.Close()
                client.Close()
                client = undefined
            )
        )
        catch
        (
            log ("Listener error: " + (getCurrentException()))
            if client != undefined do (try(client.Close())catch())
        )
        polling = false
    ),

    fn stop =
    (
        if timer != undefined do
        (
            try(timer.Stop())catch()
            try(dotNet.removeAllEventHandlers timer)catch()
            timer = undefined
        )

        if listener != undefined do
        (
            try(listener.Stop())catch()
            listener = undefined
        )

        log "Stopped."
    ),

    fn start requestedPort:5025 =
    (
        stop()
        local currentProcess = (dotNetClass "System.Diagnostics.Process").GetCurrentProcess()
        processId = currentProcess.Id
        local ipAddress = (dotNetClass "System.Net.IPAddress").Parse "127.0.0.1"
        local selectedPort = undefined

        for candidatePort = requestedPort to maxPort while selectedPort == undefined do
        (
            local candidateListener = dotNetObject "System.Net.Sockets.TcpListener" ipAddress candidatePort
            try
            (
                candidateListener.Start()
                listener = candidateListener
                selectedPort = candidatePort
            )
            catch
            (
                try(candidateListener.Stop())catch()
            )
        )

        if selectedPort == undefined then
        (
            log ("Could not find a free listener port from " + (requestedPort as string) + " to " + (maxPort as string) + ".")
            return false
        )

        port = selectedPort

        timer = dotNetObject "System.Windows.Forms.Timer"
        timer.Interval = 300
        dotNet.addEventHandler timer "Tick" pollListener
        timer.Start()

        log ("Listening on 127.0.0.1:" + (port as string))
        if not selectedTargetIsRunning() do selectTarget()
        true
    )
)

try(if RhinoMaxBridge != undefined do RhinoMaxBridge.stop())catch()
RhinoMaxBridge = RhinoMaxBridgeStruct()
try (
    dotNet.loadAssembly ((getFilenamePath (getSourceFileName())) + "RmsFast020.dll")
    RhinoMaxBridge.fastMesh = dotNetClass "RhinoMaxSync020.FastMesh"
    RhinoMaxBridge.log "v0.2.0 FastMesh loaded"
) catch (RhinoMaxBridge.log ("FastMesh unavailable, legacy mode: " + getCurrentException()))
global RmsFastTestOnly
if RmsFastTestOnly != true do RhinoMaxBridge.start requestedPort:5025
