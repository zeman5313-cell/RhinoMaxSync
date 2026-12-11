macroScript RhinoMaxSyncSelectTarget
category:"Rhino 同步插件"
internalCategory:"RhinoMaxSync"
toolTip:"将当前 MAX 设为 Rhino 同步目标并开始同步"
buttonText:"选择当前 MAX 并开始同步"
iconName:"RhinoMaxSync"
(
    on execute do
    (
        global RhinoMaxBridge

        local bridgePaths = #(
            @"C:\Program Files\Autodesk\3ds Max 2025\scripts\RhinoMaxSync\RhinoMaxBridge.ms",
            (getDir #userScripts + "\\RhinoMaxSync\\RhinoMaxBridge.ms"),
            (getDir #scripts + "\\RhinoMaxSync\\RhinoMaxBridge.ms")
        )
        if RhinoMaxBridge == undefined or RhinoMaxBridge.listener == undefined do
        (
            for bridgePath in bridgePaths do
            (
                if doesFileExist bridgePath do
                (
                    try(fileIn bridgePath)catch(format "RhinoMaxSync bridge load failed: %\n" (getCurrentException()))
                    exit
                )
            )
        )

        if RhinoMaxBridge == undefined then
        (
            messageBox "RhinoMaxSync 监听器尚未启动，请重新打开 MAX。" title:"Rhino 同步插件"
        )
        else
        (
            if RhinoMaxBridge.polling then
            (
                format "RhinoMaxSync: an import is already in progress.\n"
            )
            else
            (
                local selected = RhinoMaxBridge.showSyncManager()
                if selected then
                    format "RhinoMaxSync toolbar sync confirmed.\n"
                else
                    format "RhinoMaxSync toolbar sync cancelled or no pending request.\n"
            )
        )
    )
)
