(
    local env = dotNetClass "System.Environment"
    local root = env.GetEnvironmentVariable "RMS_TEST_DIR"
    local outFile = createFile (root + "\\check.txt")
    try (
        global RmsFastTestOnly = true
        fileIn (root + "\\RhinoMaxBridge.ms")
        local b = RhinoMaxBridge
        format "module %\n" b.fastMesh to:outFile
        flush outFile
        if b.fastMesh == undefined do throw "No module"
        for key in #("RMS_QUAD","RMS_SAMPLE","RMS_RAIL","RMS_BIG") do (
            local path = env.GetEnvironmentVariable key
            local start = timeStamp()
            local n = mesh vertices:#() faces:#()
            local result = b.fastMesh.Fill n.handle path
            update n
            format "% % ms=% verts=% faces=% uv=%\n" key result (timeStamp()-start) n.numverts n.numfaces (getNumTVerts n.mesh) to:outFile
            flush outFile
            if result != "OK" do throw result
            if key=="RMS_QUAD" or key=="RMS_SAMPLE" do (
                start=timeStamp()
                local old = b.createLegacyMesh path 1 1
                format "legacy ms=% sm=% id=%\n" (timeStamp()-start) (getFaceSmoothGroup old.mesh 1) (getFaceMatID old.mesh 1) to:outFile
                if old.numverts!=n.numverts or old.numfaces!=n.numfaces or (getNumTVerts old.mesh)!=(getNumTVerts n.mesh) do throw "counts"
                for i=1 to n.numverts where distance (getVert old i) (getVert n i)>0.001 do throw "vertex"
                for i=1 to (getNumTVerts n.mesh) where distance (getTVert old i) (getTVert n i)>0.0001 do throw "uv"
                for i=1 to n.numfaces do (
                    if (getFace old i)!=(getFace n i) or (getTVFace old i)!=(getTVFace n i) do throw "face"
                    for j=1 to 3 where (getEdgeVis old i j)!=(getEdgeVis n i j) do throw "edge"
                )
                delete old
            )
            delete n
        )
        local testManifest = env.GetEnvironmentVariable "RMS_TEST_MANIFEST"
        if testManifest != undefined do (
            for passIndex=1 to 2 do (
                local started=timeStamp()
                if not (b.syncManifest testManifest) do throw "manifest failed"
                local nodes=for obj in geometry where (b.getRhinoGuid obj)!="" collect obj
                format "pass=% nodes=% ms=%\n" passIndex nodes.count (timeStamp()-started) to:outFile
                if nodes.count!=10 do throw "node count"
                for obj in nodes do (
                    if obj.material==undefined or (getNumTVerts obj.mesh)==0 do throw "material or UV missing"
                )
            )
        )
        format "PASS\n" to:outFile
    ) catch (format "FAIL %\n" (getCurrentException()) to:outFile)
    close outFile
)
