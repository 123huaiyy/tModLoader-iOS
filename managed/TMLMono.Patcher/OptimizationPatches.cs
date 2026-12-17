using Mono.Cecil;
using Mono.Cecil.Cil;
using Mono.Cecil.Rocks;

namespace TMLMono.Patcher;

internal static class OptimizationPatches
{
    public static void PatchFnaLz4Xnb(ModuleDefinition mod, ModuleDefinition fixesMod)
    {
        TypeDefinition helpersType = fixesMod.GetType("TMLMono.GameFixes.CompatStartupHelpers")
            ?? throw new InvalidOperationException("TMLMono.GameFixes.CompatStartupHelpers not found");
        MethodDefinition decompressDef = helpersType.Methods.First(m => m.Name == "DecompressXnbLz4Stream" && m.Parameters.Count == 3);
        MethodReference decompressRef = mod.ImportReference(decompressDef);

        TypeDefinition contentMgr = mod.GetType("Microsoft.Xna.Framework.Content.ContentManager")
            ?? throw new InvalidOperationException("Microsoft.Xna.Framework.Content.ContentManager not found");
        MethodDefinition getReader = contentMgr.Methods.First(m => m.Name == "GetContentReaderFromXnb" && m.Parameters.Count == 5);

        getReader.Body.SimplifyMacros();
        var instrs = getReader.Body.Instructions;
        ILProcessor il = getReader.Body.GetILProcessor();

        // Find `callvirt Byte BinaryReader::ReadByte()` right before `ldc.i4 128; and`
        Instruction? flagsReadCall = null;
        for (int i = 0; i + 2 < instrs.Count; i++)
        {
            if (instrs[i].OpCode == OpCodes.Callvirt
                && instrs[i].Operand is MethodReference mr && mr.Name == "ReadByte"
                && instrs[i + 1].OpCode == OpCodes.Ldc_I4 && instrs[i + 1].Operand is int mask && mask == 128
                && instrs[i + 2].OpCode == OpCodes.And)
            {
                flagsReadCall = instrs[i];
                break;
            }
        }
        if (flagsReadCall == null)
            throw new InvalidOperationException("Could not locate XNB flags ReadByte() in ContentManager.GetContentReaderFromXnb");

        // Find `callvirt Int32 ReadInt32(); stloc lenVar; brfalse uncompressedTarget`
        Instruction? compressedBranch = null;
        VariableDefinition? lenVar = null;
        for (int i = 0; i + 2 < instrs.Count; i++)
        {
            if (instrs[i].OpCode == OpCodes.Callvirt
                && instrs[i].Operand is MethodReference mr && mr.Name == "ReadInt32"
                && instrs[i + 1].OpCode == OpCodes.Stloc && instrs[i + 1].Operand is VariableDefinition lv
                && instrs[i + 2].OpCode == OpCodes.Brfalse)
            {
                compressedBranch = instrs[i + 2];
                lenVar = lv;
                break;
            }
        }
        if (compressedBranch == null || lenVar == null || compressedBranch.Operand is not Instruction uncompressedTarget)
            throw new InvalidOperationException("Could not locate LZX brfalse branch in ContentManager.GetContentReaderFromXnb");

        // Find `MemoryStream V_5` stored after `newobj MemoryStream` AND the `newobj ContentReader` start (`ldarg.0`)
        Instruction? decompReaderStart = null;
        VariableDefinition? decompStreamVar = null;
        for (int i = 6; i < instrs.Count; i++)
        {
            if (instrs[i].OpCode == OpCodes.Newobj
                && instrs[i].Operand is MethodReference mr
                && mr.DeclaringType.FullName == "Microsoft.Xna.Framework.Content.ContentReader"
                && IsLdargSlot(instrs[i - 6], getReader, 0)
                && IsLdlocVar(instrs[i - 5], out VariableDefinition? sv))
            {
                decompReaderStart = instrs[i - 6];
                decompStreamVar = sv;
                break;
            }
        }
        if (decompReaderStart == null || decompStreamVar == null)
            throw new InvalidOperationException("Could not locate ContentReader construction anchor in GetContentReaderFromXnb");

        // Locate xnbReader.ReadInt32() MethodReference from the existing instruction before compressedBranch
        MethodReference readInt32Ref = (MethodReference)compressedBranch.Previous.Previous.Operand;

        VariableDefinition flagsVar = new(mod.TypeSystem.Byte);
        getReader.Body.Variables.Add(flagsVar);

        il.InsertAfter(flagsReadCall, il.Create(OpCodes.Stloc, flagsVar));
        il.InsertAfter(flagsReadCall, il.Create(OpCodes.Dup));

        Instruction lz4CheckStart = il.Create(OpCodes.Ldloc, flagsVar);
        compressedBranch.Operand = lz4CheckStart;

        Instruction[] lz4Block =
        {
            lz4CheckStart,
            il.Create(OpCodes.Ldc_I4_S, (sbyte)0x40),
            il.Create(OpCodes.And),
            il.Create(OpCodes.Brfalse, uncompressedTarget),
            il.Create(OpCodes.Ldarg_2),
            il.Create(OpCodes.Ldind_Ref),
            il.Create(OpCodes.Ldloc, lenVar),
            il.Create(OpCodes.Ldc_I4_S, (sbyte)14),
            il.Create(OpCodes.Sub),
            il.Create(OpCodes.Ldarg_3),
            il.Create(OpCodes.Callvirt, readInt32Ref),
            il.Create(OpCodes.Call, decompressRef),
            il.Create(OpCodes.Stloc, decompStreamVar),
            il.Create(OpCodes.Br, decompReaderStart),
        };
        foreach (Instruction ins in lz4Block)
            il.InsertBefore(uncompressedTarget, ins);

        getReader.Body.OptimizeMacros();
        Console.WriteLine("  FNA.dll: ContentManager.GetContentReaderFromXnb -> native LZ4 XNB (flags & 0x40) support added");
    }

    public static void PatchReLogicDeferredFonts(ModuleDefinition mod, ModuleDefinition fixesMod)
    {
        TypeDefinition fontCacheType = fixesMod.GetType("TMLMono.GameFixes.DeferredFontCache")
            ?? throw new InvalidOperationException("TMLMono.GameFixes.DeferredFontCache not found");

        MethodReference tryDeferRef = mod.ImportReference(
            fontCacheType.Methods.First(m => m.Name == "TryDeferFontPage" && m.Parameters.Count == 3));
        MethodReference bindPagesRef = mod.ImportReference(
            fontCacheType.Methods.First(m => m.Name == "BindDeferredFontPages" && m.Parameters.Count == 3));
        MethodReference materializeRef = mod.ImportReference(
            fontCacheType.Methods.First(m => m.Name == "MaterializeGlyphTexture" && m.Parameters.Count == 3));

        // 1. DynamicSpriteFontReader.Read -> defer Texture2D pages instead of expanding all 797 DXT3 pages to RGBA8 VRAM
        TypeDefinition readerType = mod.GetType("ReLogic.Graphics.DynamicSpriteFontReader")
            ?? throw new InvalidOperationException("ReLogic.Graphics.DynamicSpriteFontReader not found");
        MethodDefinition readMethod = readerType.Methods.First(m => m.Name == "Read" && m.Parameters.Count == 2);
        readMethod.Body.SimplifyMacros();
        var rInsns = readMethod.Body.Instructions;
        ILProcessor ril = readMethod.Body.GetILProcessor();

        VariableDefinition? fontVar = null;
        VariableDefinition? pageIdxVar = null;
        Instruction? readTexLdarg = null;
        Instruction? readTexCall = null;
        Instruction? readTexStore = null;

        for (int i = 0; i + 1 < rInsns.Count; i++)
        {
            if (fontVar == null && rInsns[i].OpCode == OpCodes.Newobj
                && rInsns[i].Operand is MethodReference ctor && ctor.DeclaringType.FullName == "ReLogic.Graphics.DynamicSpriteFont"
                && rInsns[i + 1].OpCode == OpCodes.Stloc && rInsns[i + 1].Operand is VariableDefinition fv)
            {
                fontVar = fv;
            }
            if (pageIdxVar == null && rInsns[i].OpCode == OpCodes.Newarr
                && rInsns[i].Operand is TypeReference tr && tr.FullName == "ReLogic.Graphics.FontPage"
                && i + 3 < rInsns.Count
                && rInsns[i + 3].OpCode == OpCodes.Stloc && rInsns[i + 3].Operand is VariableDefinition pv)
            {
                pageIdxVar = pv;
            }
            if (readTexCall == null && i > 0 && IsLdargSlot(rInsns[i - 1], readMethod, 1)
                && rInsns[i].OpCode == OpCodes.Callvirt
                && rInsns[i].Operand is GenericInstanceMethod gim
                && gim.Name == "ReadObject"
                && gim.GenericArguments.Count == 1
                && gim.GenericArguments[0].FullName == "Microsoft.Xna.Framework.Graphics.Texture2D"
                && rInsns[i + 1].OpCode == OpCodes.Stloc)
            {
                readTexLdarg = rInsns[i - 1];
                readTexCall = rInsns[i];
                readTexStore = rInsns[i + 1];
            }
        }
        if (fontVar == null || pageIdxVar == null || readTexLdarg == null || readTexCall == null || readTexStore == null)
            throw new InvalidOperationException("Failed to locate DynamicSpriteFontReader.Read page Texture2D pattern");

        Instruction deferCheck = ril.Create(OpCodes.Ldarg_1);
        Instruction pushNull = ril.Create(OpCodes.Ldnull);

        // Redirect incoming loop jump (`blt.s IL_0030`) onto deferCheck instead of old readTexLdarg
        foreach (Instruction ins in rInsns)
        {
            if (ins.Operand == readTexLdarg)
                ins.Operand = deferCheck;
        }

        Instruction[] deferSeq =
        {
            deferCheck,
            ril.Create(OpCodes.Ldloc, fontVar),
            ril.Create(OpCodes.Ldloc, pageIdxVar),
            ril.Create(OpCodes.Call, tryDeferRef),
            ril.Create(OpCodes.Brfalse, readTexLdarg),
            pushNull,
            ril.Create(OpCodes.Br, readTexStore),
        };
        foreach (Instruction ins in deferSeq)
            ril.InsertBefore(readTexLdarg, ins);
        readMethod.Body.OptimizeMacros();

        // 2. DynamicSpriteFont.SetPages -> BindDeferredFontPages(this, pages, _spriteCharacters)
        TypeDefinition fontType = mod.GetType("ReLogic.Graphics.DynamicSpriteFont")
            ?? throw new InvalidOperationException("ReLogic.Graphics.DynamicSpriteFont not found");
        FieldDefinition spriteCharsField = fontType.Fields.First(f => f.Name == "_spriteCharacters");
        MethodDefinition setPages = fontType.Methods.First(m => m.Name == "SetPages" && m.Parameters.Count == 1);
        setPages.Body.SimplifyMacros();
        ILProcessor sil = setPages.Body.GetILProcessor();
        foreach (Instruction ret in setPages.Body.Instructions.Where(x => x.OpCode == OpCodes.Ret).ToList())
        {
            sil.InsertBefore(ret, sil.Create(OpCodes.Ldarg_0));
            sil.InsertBefore(ret, sil.Create(OpCodes.Ldarg_1));
            sil.InsertBefore(ret, sil.Create(OpCodes.Ldarg_0));
            sil.InsertBefore(ret, sil.Create(OpCodes.Ldfld, spriteCharsField));
            sil.InsertBefore(ret, sil.Create(OpCodes.Call, bindPagesRef));
        }
        setPages.Body.OptimizeMacros();

        // 3. DynamicSpriteFont.InternalDraw -> materialize Texture2D on demand ONLY when Texture == null
        MethodDefinition internalDraw = fontType.Methods.First(m => m.Name == "InternalDraw");
        internalDraw.Body.SimplifyMacros();
        var dInsns = internalDraw.Body.Instructions;
        ILProcessor dil = internalDraw.Body.GetILProcessor();

        VariableDefinition? charVar = null;
        Instruction? ldfldTex = null;
        TypeReference? texture2DType = null;
        for (int i = 0; i + 1 < dInsns.Count; i++)
        {
            if (charVar == null && dInsns[i].OpCode == OpCodes.Callvirt
                && dInsns[i].Operand is MethodReference mr && mr.DeclaringType.FullName == "System.String" && mr.Name == "get_Chars"
                && dInsns[i + 1].OpCode == OpCodes.Stloc && dInsns[i + 1].Operand is VariableDefinition cv)
            {
                charVar = cv;
            }
            if (ldfldTex == null && dInsns[i].OpCode == OpCodes.Ldfld
                && dInsns[i].Operand is FieldReference fr
                && fr.DeclaringType.FullName == "ReLogic.Graphics.DynamicSpriteFont/SpriteCharacterData"
                && fr.Name == "Texture")
            {
                ldfldTex = dInsns[i];
                texture2DType = fr.FieldType;
            }
        }
        if (charVar == null || ldfldTex == null || texture2DType == null)
            throw new InvalidOperationException("Failed to locate SpriteCharacterData.Texture in DynamicSpriteFont.InternalDraw");

        Instruction afterTex = ldfldTex.Next;
        Instruction[] matSeq =
        {
            dil.Create(OpCodes.Dup),
            dil.Create(OpCodes.Brtrue, afterTex),
            dil.Create(OpCodes.Pop),
            dil.Create(OpCodes.Ldarg_0),
            dil.Create(OpCodes.Ldloc, charVar),
            dil.Create(OpCodes.Ldarg_2),
            dil.Create(OpCodes.Call, materializeRef),
            dil.Create(OpCodes.Castclass, texture2DType),
        };
        foreach (Instruction ins in matSeq)
            dil.InsertBefore(afterTex, ins);

        internalDraw.Body.OptimizeMacros();
        Console.WriteLine("  ReLogic.dll: DynamicSpriteFontReader / InternalDraw -> lazy compressed FontPage cache active");
    }

    public static void PatchTModLoaderLocalizationAndStartup(ModuleDefinition mod, ModuleDefinition fixesMod)
    {
        TypeDefinition helpersType = fixesMod.GetType("TMLMono.GameFixes.CompatStartupHelpers")
            ?? throw new InvalidOperationException("TMLMono.GameFixes.CompatStartupHelpers not found");
        TypeDefinition hooksType = fixesMod.GetType("TMLMono.GameFixes.TmlRuntimeHooks")
            ?? throw new InvalidOperationException("TMLMono.GameFixes.TmlRuntimeHooks not found");

        // 1. Fix zh-HANS -> zh-Hans under Mono invariant globalization + case-insensitive matching
        MethodReference safeGetCultureName = mod.ImportReference(
            helpersType.Methods.First(m => m.Name == "SafeGetCultureName" && m.Parameters.Count == 1));
        MethodReference safeEqualsIgnoreCase = mod.ImportReference(
            helpersType.Methods.First(m => m.Name == "SafeStringEqualsIgnoreCase" && m.Parameters.Count == 2));

        int cultureGetNameCount = 0;
        foreach (TypeDefinition t in GetAllTypes(mod))
        {
            foreach (MethodDefinition m in t.Methods)
            {
                if (!m.HasBody)
                    continue;
                bool touched = false;
                foreach (Instruction ins in m.Body.Instructions)
                {
                    if ((ins.OpCode == OpCodes.Call || ins.OpCode == OpCodes.Callvirt)
                        && ins.Operand is MethodReference mr
                        && mr.DeclaringType?.FullName == "System.Globalization.CultureInfo"
                        && mr.Name == "get_Name" && mr.Parameters.Count == 0)
                    {
                        ins.OpCode = OpCodes.Call;
                        ins.Operand = safeGetCultureName;
                        cultureGetNameCount++;
                        touched = true;
                    }
                }
                if (touched)
                    m.Body.OptimizeMacros();
            }
        }

        int cultureEqCount = 0;
        foreach (string lambdaTypeName in new[]
        {
            "Terraria.Localization.GameCulture/<>c__DisplayClass17_0",
            "Terraria.ModLoader.LocalizationLoader/<>c__DisplayClass4_0",
        })
        {
            TypeDefinition? lt = mod.GetType(lambdaTypeName);
            MethodDefinition? lm = lt?.Methods.FirstOrDefault(m => m.HasBody && (m.Name.Contains("FromName") || m.Name.Contains("TryGetCulture")));
            if (lm != null)
            {
                foreach (Instruction ins in lm.Body.Instructions)
                {
                    if (ins.OpCode == OpCodes.Call
                        && ins.Operand is MethodReference mr
                        && mr.DeclaringType?.FullName == "System.String"
                        && mr.Name == "op_Equality" && mr.Parameters.Count == 2)
                    {
                        ins.Operand = safeEqualsIgnoreCase;
                        cultureEqCount++;
                    }
                }
            }
        }
        Console.WriteLine($"  tModLoader.dll: CultureInfo.Name normalized={cultureGetNameCount}, culture equality={cultureEqCount} (zh-Hans fix)");

        // 2. AssetInitializer.LoadAssetsWhileInInitialBlackScreen: LoadTextures(AsyncLoad=2)
        TypeDefinition assetInitType = mod.GetType("Terraria.Initializers.AssetInitializer")
            ?? throw new InvalidOperationException("Terraria.Initializers.AssetInitializer not found");
        MethodDefinition blackLoad = assetInitType.Methods.First(m => m.Name == "LoadAssetsWhileInInitialBlackScreen" && m.Parameters.Count == 0);
        {
            var insns = blackLoad.Body.Instructions;
            bool patchedTextures = false;
            for (int i = 1; i < insns.Count; i++)
            {
                if (insns[i].OpCode == OpCodes.Call && insns[i].Operand is MethodReference mr && mr.Name == "LoadTextures"
                    && insns[i - 1].OpCode == OpCodes.Ldc_I4_1)
                {
                    insns[i - 1].OpCode = OpCodes.Ldc_I4_2;
                    patchedTextures = true;
                    break;
                }
            }
            if (!patchedTextures)
                throw new InvalidOperationException("Failed to switch AssetInitializer.LoadTextures(1) -> AsyncLoad(2)");
            Console.WriteLine("  tModLoader.dll: AssetInitializer.LoadTextures -> AssetRequestMode.AsyncLoad (2)");
        }

        // 3. Program.ForceLoadAssembly(Assembly, bool): skip redundant Type/Method reflection scan in Interpreter mode
        TypeDefinition progType = mod.GetType("Terraria.Program")
            ?? throw new InvalidOperationException("Terraria.Program not found");
        MethodDefinition? forceLoadAsm = progType.Methods.FirstOrDefault(m =>
            m.Name == "ForceLoadAssembly" && m.Parameters.Count == 2
            && m.Parameters[0].ParameterType.FullName == "System.Reflection.Assembly");
        MethodReference isInterpRef = mod.ImportReference(
            hooksType.Methods.First(m => m.Name == "get_IsInterpreterMode" && m.Parameters.Count == 0));
        if (forceLoadAsm != null && forceLoadAsm.HasBody)
        {
            forceLoadAsm.Body.SimplifyMacros();
            var flInsns = forceLoadAsm.Body.Instructions;
            Instruction? staticInitCheck = null;
            for (int i = 0; i + 1 < flInsns.Count; i++)
            {
                if (flInsns[i].OpCode == OpCodes.Call && flInsns[i].Operand is MethodReference mr && mr.Name == "ForceJITOnAssembly"
                    && IsLdargSlot(flInsns[i + 1], forceLoadAsm, 1))
                {
                    staticInitCheck = flInsns[i + 1];
                    break;
                }
            }
            if (staticInitCheck != null)
            {
                ILProcessor il = forceLoadAsm.Body.GetILProcessor();
                Instruction first = flInsns[0];
                il.InsertBefore(first, il.Create(OpCodes.Call, isInterpRef));
                il.InsertBefore(first, il.Create(OpCodes.Brtrue, staticInitCheck));
                forceLoadAsm.Body.OptimizeMacros();
                Console.WriteLine("  tModLoader.dll: Program.ForceLoadAssembly -> skips reflection/JIT walk in Interpreter mode");
            }
        }

        // 4. Main.DrawSplash -> CompatStartupHelpers.AccelerateSplash(ref quickSplash, ref splashCounter, _isAsyncLoadComplete)
        TypeDefinition mainType = mod.GetType("Terraria.Main")
            ?? throw new InvalidOperationException("Terraria.Main not found");
        MethodDefinition drawSplash = mainType.Methods.First(m => m.Name == "DrawSplash" && m.Parameters.Count == 1);
        FieldDefinition quickSplashField = mainType.Fields.First(f => f.Name == "quickSplash");
        FieldDefinition splashCounterField = mainType.Fields.First(f => f.Name == "splashCounter");
        FieldDefinition asyncCompleteField = mainType.Fields.First(f => f.Name == "_isAsyncLoadComplete");
        MethodReference accelerateSplashRef = mod.ImportReference(
            helpersType.Methods.First(m => m.Name == "AccelerateSplash" && m.Parameters.Count == 3));
        {
            drawSplash.Body.SimplifyMacros();
            var dsInsns = drawSplash.Body.Instructions;
            Instruction? quickSplashAnchor = null;
            for (int i = 1; i < dsInsns.Count; i++)
            {
                if (IsLdargSlot(dsInsns[i - 1], drawSplash, 0)
                    && dsInsns[i].OpCode == OpCodes.Ldfld && dsInsns[i].Operand is FieldReference fr && fr.Name == "quickSplash")
                {
                    quickSplashAnchor = dsInsns[i - 1];
                    break;
                }
            }
            if (quickSplashAnchor == null)
                throw new InvalidOperationException("Could not locate quickSplash check in Main.DrawSplash");
            ILProcessor il = drawSplash.Body.GetILProcessor();
            il.InsertBefore(quickSplashAnchor, il.Create(OpCodes.Ldarg_0));
            il.InsertBefore(quickSplashAnchor, il.Create(OpCodes.Ldflda, quickSplashField));
            il.InsertBefore(quickSplashAnchor, il.Create(OpCodes.Ldarg_0));
            il.InsertBefore(quickSplashAnchor, il.Create(OpCodes.Ldflda, splashCounterField));
            il.InsertBefore(quickSplashAnchor, il.Create(OpCodes.Ldsfld, asyncCompleteField));
            il.InsertBefore(quickSplashAnchor, il.Create(OpCodes.Call, accelerateSplashRef));
            drawSplash.Body.OptimizeMacros();
            Console.WriteLine("  tModLoader.dll: Main.DrawSplash -> AccelerateSplash skips idle logo frames");
        }

        // 5. Batch music cue loading yields (`(i & 15) == 0`) inside Main.<LoadMusic_InSteps>
        MethodDefinition? loadMusicMoveNext = mainType.NestedTypes
            .FirstOrDefault(nt => nt.Name.Contains("LoadMusic_InSteps", StringComparison.Ordinal))
            ?.Methods.FirstOrDefault(m => m.Name == "MoveNext");
        if (loadMusicMoveNext != null && loadMusicMoveNext.HasBody)
        {
            loadMusicMoveNext.Body.SimplifyMacros();
            var lmInsns = loadMusicMoveNext.Body.Instructions;
            Instruction? afterLoadCue = null;
            Instruction? incrementTarget = null;
            FieldReference? idxField = null;
            for (int i = 0; i + 1 < lmInsns.Count; i++)
            {
                if (afterLoadCue == null && lmInsns[i].OpCode == OpCodes.Callvirt
                    && lmInsns[i].Operand is MethodReference mr && mr.Name == "LoadCue")
                {
                    afterLoadCue = lmInsns[i + 1];
                }
                else if (afterLoadCue != null && lmInsns[i].OpCode == OpCodes.Ldfld
                    && lmInsns[i].Operand is FieldReference fr && fr.Name.Contains("<i>"))
                {
                    idxField = fr;
                    incrementTarget = lmInsns[i - 1]; // ldarg.0 before ldfld <i>
                    break;
                }
            }
            if (afterLoadCue != null && incrementTarget != null && idxField != null)
            {
                ILProcessor il = loadMusicMoveNext.Body.GetILProcessor();
                il.InsertBefore(afterLoadCue, il.Create(OpCodes.Ldarg_0));
                il.InsertBefore(afterLoadCue, il.Create(OpCodes.Ldfld, idxField));
                il.InsertBefore(afterLoadCue, il.Create(OpCodes.Ldc_I4_S, (sbyte)15));
                il.InsertBefore(afterLoadCue, il.Create(OpCodes.And));
                il.InsertBefore(afterLoadCue, il.Create(OpCodes.Brtrue, incrementTarget));
                loadMusicMoveNext.Body.OptimizeMacros();
                Console.WriteLine("  tModLoader.dll: Main.LoadMusic_InSteps -> yields every 16 cues (~92 -> ~6 frames)");
            }
        }

        // 6. Startup & per-frame memory trim + lightweight Update/Draw timing telemetry
        MethodReference trimMemRef = mod.ImportReference(
            helpersType.Methods.First(m => m.Name == "TrimStartupMemory" && m.Parameters.Count == 1));
        AppendTrim(assetInitType.Methods.First(m => m.Name == "LoadFonts" && m.Parameters.Count == 1), trimMemRef, "LoadFonts");
        MethodDefinition? samplesInit = mod.GetType("Terraria.ID.ContentSamples")?.Methods.FirstOrDefault(m => m.Name == "Initialize" && m.Parameters.Count == 0);
        if (samplesInit != null) AppendTrim(samplesInit, trimMemRef, "ContentSamples");
        MethodDefinition? modContentLoad = mod.GetType("Terraria.ModLoader.ModContent")?.Methods.FirstOrDefault(m => m.Name == "Load" && m.Parameters.Count == 1);
        if (modContentLoad != null) AppendTrim(modContentLoad, trimMemRef, "ModContent");

        MethodDefinition mainUpdate = mainType.Methods.First(m => m.Name == "Update" && m.Parameters.Count == 1);
        MethodReference beginUpd = mod.ImportReference(helpersType.Methods.First(m => m.Name == "BeginUpdateSample" && m.Parameters.Count == 0));
        MethodReference endUpd = mod.ImportReference(helpersType.Methods.First(m => m.Name == "EndUpdateSample" && m.Parameters.Count == 0));
        PrependVoidCall(mainUpdate, beginUpd);
        AppendVoidCall(mainUpdate, endUpd);

        MethodDefinition mainDraw = mainType.Methods.First(m => m.Name == "Draw" && m.Parameters.Count == 1);
        MethodReference beginDraw = mod.ImportReference(helpersType.Methods.First(m => m.Name == "BeginDrawSample" && m.Parameters.Count == 0));
        MethodReference onAfterDrawMem = mod.ImportReference(
            helpersType.Methods.First(m => m.Name == "OnAfterDrawMemoryCheck" && m.Parameters.Count == 0));
        PrependVoidCall(mainDraw, beginDraw);
        InsertBeforeCallOrAppend(mainDraw, "OnAfterGameDraw", onAfterDrawMem);
        Console.WriteLine("  tModLoader.dll: Startup heap trims + Main.Update/Draw perf & OnAfterDrawMemoryCheck hooked");

        // 7. FrameSkipMode.Subtle VSync jitter tolerance (prevent 60Hz CADisplayLink jitter from causing half-rate SuppressDraw)
        PatchFrameSkipSubtleTolerance(mainType);

        // 8. Native/AOT fast paths for LightMap.Blur, Lighting.GetCornerColors, and Lighting.GetColor
        PatchLightingFastPaths(mod, mainType, helpersType);
    }

    private static void PrependVoidCall(MethodDefinition method, MethodReference target)
    {
        if (!method.HasBody || method.Body.Instructions.Count == 0) return;
        method.Body.SimplifyMacros();
        ILProcessor il = method.Body.GetILProcessor();
        il.InsertBefore(method.Body.Instructions[0], il.Create(OpCodes.Call, target));
        method.Body.OptimizeMacros();
    }

    private static void InsertBeforeCallOrAppend(MethodDefinition method, string callMethodName, MethodReference target)
    {
        if (!method.HasBody) return;
        method.Body.SimplifyMacros();
        ILProcessor il = method.Body.GetILProcessor();
        Instruction? callIns = method.Body.Instructions.FirstOrDefault(x =>
            x.OpCode == OpCodes.Call && x.Operand is MethodReference mr && mr.Name == callMethodName);
        if (callIns != null)
        {
            // Mutate target call site first? Instead move operands so existing branch targets hitting `callIns` hit `target` first!
            MethodReference origOperand = (MethodReference)callIns.Operand;
            OpCode origOp = callIns.OpCode;
            callIns.OpCode = OpCodes.Call;
            callIns.Operand = target;
            il.InsertAfter(callIns, il.Create(origOp, origOperand));
            method.Body.OptimizeMacros();
            return;
        }
        method.Body.OptimizeMacros();
        AppendVoidCall(method, target);
    }

    private static void PatchFrameSkipSubtleTolerance(TypeDefinition mainType)
    {
        MethodDefinition? doUpdate = mainType.Methods.FirstOrDefault(m => m.Name == "DoUpdate" && m.Parameters.Count == 1);
        if (doUpdate == null || !doUpdate.HasBody) return;

        var insns = doUpdate.Body.Instructions;
        for (int i = 0; i + 2 < insns.Count; i++)
        {
            if (insns[i].OpCode == OpCodes.Ldsfld && insns[i].Operand is FieldReference fr && fr.Name == "UpdateTimeAccumulator"
                && insns[i + 1].OpCode == OpCodes.Ldc_R8 && insns[i + 1].Operand is double threshold
                && threshold > 0.016 && threshold < 0.017
                && (insns[i + 2].OpCode == OpCodes.Bge_Un || insns[i + 2].OpCode == OpCodes.Bge_Un_S))
            {
                // Verify this is the SuppressDraw check (followed within 12 insns by SuppressDraw), NOT the -= 1/60 subtraction.
                bool isSuppressCheck = false;
                for (int k = i + 3; k < Math.Min(i + 16, insns.Count); k++)
                {
                    if (insns[k].Operand is MethodReference mr && mr.Name == "SuppressDraw")
                    {
                        isSuppressCheck = true;
                        break;
                    }
                }
                if (isSuppressCheck)
                {
                    insns[i + 1].Operand = 0.0150;
                    Console.WriteLine($"  tModLoader.dll: Main.DoUpdate Subtle Draw threshold {threshold:F6} -> 0.0150 (anti-jitter)");
                    return;
                }
            }
        }
    }

    private static void PatchLightingFastPaths(ModuleDefinition mod, TypeDefinition mainType, TypeDefinition helpersType)
    {
        TypeDefinition? lightMapType = mod.GetType("Terraria.Graphics.Light.LightMap");
        TypeDefinition? fastRandomType = mod.GetType("Terraria.Utilities.FastRandom");
        TypeDefinition? lightEngineType = mod.GetType("Terraria.Graphics.Light.LightingEngine");
        TypeDefinition? lightingType = mod.GetType("Terraria.Lighting");
        TypeDefinition? vertexColorsType = mod.GetType("Terraria.Graphics.VertexColors");
        if (lightMapType == null || fastRandomType == null || lightEngineType == null || lightingType == null || vertexColorsType == null)
            return;

        FieldDefinition lmColors = lightMapType.Fields.First(f => f.Name == "_colors");
        FieldDefinition lmMask = lightMapType.Fields.First(f => f.Name == "_mask");
        FieldDefinition lmRandom = lightMapType.Fields.First(f => f.Name == "_random");
        FieldDefinition lmWaterDecay = lightMapType.Fields.First(f => f.Name == "<LightDecayThroughWater>k__BackingField");
        FieldDefinition lmHoneyDecay = lightMapType.Fields.First(f => f.Name == "<LightDecayThroughHoney>k__BackingField");
        FieldDefinition leActiveMap = lightEngineType.Fields.First(f => f.Name == "_activeLightMap");
        FieldDefinition leActiveArea = lightEngineType.Fields.First(f => f.Name == "_activeProcessedArea");
        FieldDefinition ltActiveEngine = lightingType.Fields.First(f => f.Name == "_activeEngine");

        // Ensure cross-type IL access inside tModLoader.dll passes verification.
        foreach (FieldDefinition fd in new[] { lmColors, lmMask, lmRandom, lmWaterDecay, lmHoneyDecay, leActiveMap, leActiveArea, ltActiveEngine })
            fd.Attributes = (fd.Attributes & ~FieldAttributes.FieldAccessMask) | FieldAttributes.Public;

        MethodDefinition frGetSeed = fastRandomType.Methods.First(m => m.Name == "get_Seed");
        MethodDefinition frSetSeed = fastRandomType.Methods.First(m => m.Name == "set_Seed");
        frGetSeed.Attributes = (frGetSeed.Attributes & ~MethodAttributes.MemberAccessMask) | MethodAttributes.Public;
        frSetSeed.Attributes = (frSetSeed.Attributes & ~MethodAttributes.MemberAccessMask) | MethodAttributes.Public;

        TypeReference vec3Type = ((ArrayType)lmColors.FieldType).ElementType;
        TypeDefinition vec3Def = vec3Type.Resolve();
        FieldReference vec3X = mod.ImportReference(vec3Def.Fields.First(f => f.Name == "X"));
        FieldReference vec3Y = mod.ImportReference(vec3Def.Fields.First(f => f.Name == "Y"));
        FieldReference vec3Z = mod.ImportReference(vec3Def.Fields.First(f => f.Name == "Z"));

        TypeReference maskElemType = ((ArrayType)lmMask.FieldType).ElementType;
        TypeDefinition rectDef = leActiveArea.FieldType.Resolve();
        FieldReference rectX = mod.ImportReference(rectDef.Fields.First(f => f.Name == "X"));
        FieldReference rectY = mod.ImportReference(rectDef.Fields.First(f => f.Name == "Y"));
        FieldReference rectW = mod.ImportReference(rectDef.Fields.First(f => f.Name == "Width"));
        FieldReference rectH = mod.ImportReference(rectDef.Fields.First(f => f.Name == "Height"));

        MethodReference lmGetW = lightMapType.Methods.First(m => m.Name == "get_Width");
        MethodReference lmGetH = lightMapType.Methods.First(m => m.Name == "get_Height");
        MethodReference lmGetPad = lightMapType.Methods.First(m => m.Name == "get_NonVisiblePadding");
        MethodReference lmGetAir = lightMapType.Methods.First(m => m.Name == "get_LightDecayThroughAir");
        MethodReference lmGetSolid = lightMapType.Methods.First(m => m.Name == "get_LightDecayThroughSolid");

        // 8a. LightMap.Blur() -> native ARM64 C tml_bridge_lightmap_blur (with fallback to BlurPass if non-iOS)
        MethodDefinition? blurMethod = lightMapType.Methods.FirstOrDefault(m => m.Name == "Blur" && m.Parameters.Count == 0 && m.HasBody);
        MethodReference fastBlurRef = mod.ImportReference(helpersType.Methods.First(m => m.Name == "TryFastLightMapBlur" && m.Parameters.Count == 16));
        if (blurMethod != null)
        {
            var body = blurMethod.Body;
            body.SimplifyMacros();
            body.InitLocals = true;
            var pColors = new VariableDefinition(new PinnedType(new ByReferenceType(vec3Type)));
            var pMask = new VariableDefinition(new PinnedType(new ByReferenceType(maskElemType)));
            var vSeed = new VariableDefinition(mod.TypeSystem.UInt64);
            var vOk = new VariableDefinition(mod.TypeSystem.Boolean);
            body.Variables.Add(pColors);
            body.Variables.Add(pMask);
            body.Variables.Add(vSeed);
            body.Variables.Add(vOk);

            ILProcessor il = body.GetILProcessor();
            Instruction origFirst = body.Instructions[0];
            var ins = new List<Instruction>
            {
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Ldfld, lmColors),
                il.Create(OpCodes.Brfalse, origFirst),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Ldfld, lmColors),
                il.Create(OpCodes.Ldlen),
                il.Create(OpCodes.Conv_I4),
                il.Create(OpCodes.Brfalse, origFirst),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Ldfld, lmMask),
                il.Create(OpCodes.Brfalse, origFirst),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Ldfld, lmMask),
                il.Create(OpCodes.Ldlen),
                il.Create(OpCodes.Conv_I4),
                il.Create(OpCodes.Brfalse, origFirst),

                // Pin array elem 0
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Ldfld, lmColors),
                il.Create(OpCodes.Ldc_I4_0),
                il.Create(OpCodes.Ldelema, vec3Type),
                il.Create(OpCodes.Stloc, pColors),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Ldfld, lmMask),
                il.Create(OpCodes.Ldc_I4_0),
                il.Create(OpCodes.Ldelema, maskElemType),
                il.Create(OpCodes.Stloc, pMask),

                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Ldflda, lmRandom),
                il.Create(OpCodes.Call, frGetSeed),
                il.Create(OpCodes.Stloc, vSeed),

                il.Create(OpCodes.Ldloc, pColors),
                il.Create(OpCodes.Conv_I),
                il.Create(OpCodes.Ldloc, pMask),
                il.Create(OpCodes.Conv_I),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Ldfld, lmColors),
                il.Create(OpCodes.Ldlen),
                il.Create(OpCodes.Conv_I4),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Ldfld, lmMask),
                il.Create(OpCodes.Ldlen),
                il.Create(OpCodes.Conv_I4),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Call, lmGetW),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Call, lmGetH),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Call, lmGetPad),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Call, lmGetAir),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Call, lmGetSolid),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Ldflda, lmWaterDecay),
                il.Create(OpCodes.Ldfld, vec3X),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Ldflda, lmWaterDecay),
                il.Create(OpCodes.Ldfld, vec3Y),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Ldflda, lmWaterDecay),
                il.Create(OpCodes.Ldfld, vec3Z),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Ldflda, lmHoneyDecay),
                il.Create(OpCodes.Ldfld, vec3X),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Ldflda, lmHoneyDecay),
                il.Create(OpCodes.Ldfld, vec3Y),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Ldflda, lmHoneyDecay),
                il.Create(OpCodes.Ldfld, vec3Z),
                il.Create(OpCodes.Ldloca, vSeed),
                il.Create(OpCodes.Call, fastBlurRef),
                il.Create(OpCodes.Stloc, vOk),

                // Unpin
                il.Create(OpCodes.Ldc_I4_0),
                il.Create(OpCodes.Conv_U),
                il.Create(OpCodes.Stloc, pColors),
                il.Create(OpCodes.Ldc_I4_0),
                il.Create(OpCodes.Conv_U),
                il.Create(OpCodes.Stloc, pMask),

                il.Create(OpCodes.Ldloc, vOk),
                il.Create(OpCodes.Brfalse, origFirst),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Ldflda, lmRandom),
                il.Create(OpCodes.Ldloc, vSeed),
                il.Create(OpCodes.Call, frSetSeed),
                il.Create(OpCodes.Ret),
            };
            foreach (Instruction i in ins) il.InsertBefore(origFirst, i);
            body.OptimizeMacros();
            Console.WriteLine("  tModLoader.dll: LightMap.Blur -> native ARM64 C (tml_bridge_lightmap_blur)");
        }

        // 8b. Lighting.GetCornerColors -> AOT ARM64 CompatStartupHelpers.TryFastCornerColors (replaces 9 virtual calls)
        MethodDefinition? getCornerColors = lightingType.Methods.FirstOrDefault(m =>
            m.Name == "GetCornerColors" && m.Parameters.Count == 4
            && m.Parameters[0].ParameterType.FullName == "System.Int32");
        MethodReference ltGetGlobalBrightness = lightingType.Methods.First(m => m.Name == "get_GlobalBrightness");
        MethodReference fastCornerRef = mod.ImportReference(helpersType.Methods.First(m => m.Name == "TryFastCornerColors" && m.Parameters.Count == 15));
        FieldDefinition vcTL = vertexColorsType.Fields.First(f => f.Name == "TopLeftColor");
        FieldDefinition vcTR = vertexColorsType.Fields.First(f => f.Name == "TopRightColor");
        FieldDefinition vcBL = vertexColorsType.Fields.First(f => f.Name == "BottomLeftColor");
        FieldDefinition vcBR = vertexColorsType.Fields.First(f => f.Name == "BottomRightColor");
        TypeDefinition colorDef = vcTL.FieldType.Resolve();
        MethodReference colorSetPacked = mod.ImportReference(colorDef.Methods.First(m => m.Name == "set_PackedValue" && m.Parameters.Count == 1));

        if (getCornerColors != null && getCornerColors.HasBody)
        {
            var body = getCornerColors.Body;
            body.SimplifyMacros();
            body.InitLocals = true;
            var vEngine = new VariableDefinition(lightEngineType);
            var vMap = new VariableDefinition(lightMapType);
            var vArr = new VariableDefinition(lmColors.FieldType);
            var pColors = new VariableDefinition(new PinnedType(new ByReferenceType(vec3Type)));
            var vC0 = new VariableDefinition(mod.TypeSystem.UInt32);
            var vC1 = new VariableDefinition(mod.TypeSystem.UInt32);
            var vC2 = new VariableDefinition(mod.TypeSystem.UInt32);
            var vC3 = new VariableDefinition(mod.TypeSystem.UInt32);
            var vOk = new VariableDefinition(mod.TypeSystem.Boolean);
            body.Variables.Add(vEngine);
            body.Variables.Add(vMap);
            body.Variables.Add(vArr);
            body.Variables.Add(pColors);
            body.Variables.Add(vC0);
            body.Variables.Add(vC1);
            body.Variables.Add(vC2);
            body.Variables.Add(vC3);
            body.Variables.Add(vOk);

            ILProcessor il = body.GetILProcessor();
            Instruction origFirst = body.Instructions[0];
            var ins = new List<Instruction>
            {
                il.Create(OpCodes.Ldsfld, ltActiveEngine),
                il.Create(OpCodes.Isinst, lightEngineType),
                il.Create(OpCodes.Stloc, vEngine),
                il.Create(OpCodes.Ldloc, vEngine),
                il.Create(OpCodes.Brfalse, origFirst),

                il.Create(OpCodes.Ldloc, vEngine),
                il.Create(OpCodes.Ldfld, leActiveMap),
                il.Create(OpCodes.Stloc, vMap),
                il.Create(OpCodes.Ldloc, vMap),
                il.Create(OpCodes.Brfalse, origFirst),

                il.Create(OpCodes.Ldloc, vMap),
                il.Create(OpCodes.Ldfld, lmColors),
                il.Create(OpCodes.Stloc, vArr),
                il.Create(OpCodes.Ldloc, vArr),
                il.Create(OpCodes.Brfalse, origFirst),
                il.Create(OpCodes.Ldloc, vArr),
                il.Create(OpCodes.Ldlen),
                il.Create(OpCodes.Conv_I4),
                il.Create(OpCodes.Brfalse, origFirst),

                il.Create(OpCodes.Ldloc, vArr),
                il.Create(OpCodes.Ldc_I4_0),
                il.Create(OpCodes.Ldelema, vec3Type),
                il.Create(OpCodes.Stloc, pColors),

                il.Create(OpCodes.Ldloc, pColors),
                il.Create(OpCodes.Conv_I),
                il.Create(OpCodes.Ldloc, vArr),
                il.Create(OpCodes.Ldlen),
                il.Create(OpCodes.Conv_I4),
                il.Create(OpCodes.Ldloc, vMap),
                il.Create(OpCodes.Call, lmGetW),
                il.Create(OpCodes.Ldloc, vMap),
                il.Create(OpCodes.Call, lmGetH),
                il.Create(OpCodes.Ldloc, vEngine),
                il.Create(OpCodes.Ldflda, leActiveArea),
                il.Create(OpCodes.Ldfld, rectX),
                il.Create(OpCodes.Ldloc, vEngine),
                il.Create(OpCodes.Ldflda, leActiveArea),
                il.Create(OpCodes.Ldfld, rectY),
                il.Create(OpCodes.Ldloc, vEngine),
                il.Create(OpCodes.Ldflda, leActiveArea),
                il.Create(OpCodes.Ldfld, rectW),
                il.Create(OpCodes.Ldloc, vEngine),
                il.Create(OpCodes.Ldflda, leActiveArea),
                il.Create(OpCodes.Ldfld, rectH),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Ldarg_1),
                il.Create(OpCodes.Call, ltGetGlobalBrightness),
                il.Create(OpCodes.Ldarg_3),
                il.Create(OpCodes.Mul),
                il.Create(OpCodes.Ldc_R4, 63.75f),
                il.Create(OpCodes.Mul),
                il.Create(OpCodes.Ldloca, vC0),
                il.Create(OpCodes.Ldloca, vC1),
                il.Create(OpCodes.Ldloca, vC2),
                il.Create(OpCodes.Ldloca, vC3),
                il.Create(OpCodes.Call, fastCornerRef),
                il.Create(OpCodes.Stloc, vOk),

                il.Create(OpCodes.Ldc_I4_0),
                il.Create(OpCodes.Conv_U),
                il.Create(OpCodes.Stloc, pColors),

                il.Create(OpCodes.Ldloc, vOk),
                il.Create(OpCodes.Brfalse, origFirst),

                il.Create(OpCodes.Ldarg_2),
                il.Create(OpCodes.Ldflda, vcTL),
                il.Create(OpCodes.Ldloc, vC0),
                il.Create(OpCodes.Call, colorSetPacked),

                il.Create(OpCodes.Ldarg_2),
                il.Create(OpCodes.Ldflda, vcTR),
                il.Create(OpCodes.Ldloc, vC1),
                il.Create(OpCodes.Call, colorSetPacked),

                il.Create(OpCodes.Ldarg_2),
                il.Create(OpCodes.Ldflda, vcBL),
                il.Create(OpCodes.Ldloc, vC2),
                il.Create(OpCodes.Call, colorSetPacked),

                il.Create(OpCodes.Ldarg_2),
                il.Create(OpCodes.Ldflda, vcBR),
                il.Create(OpCodes.Ldloc, vC3),
                il.Create(OpCodes.Call, colorSetPacked),
                il.Create(OpCodes.Ret),
            };
            foreach (Instruction i in ins) il.InsertBefore(origFirst, i);
            body.OptimizeMacros();
            Console.WriteLine("  tModLoader.dll: Lighting.GetCornerColors -> AOT ARM64 fast path (TryFastCornerColors)");
        }

        // 8c. Lighting.GetColor(int, int) -> AOT ARM64 CompatStartupHelpers.TryFastGetColorPacked
        MethodDefinition? getColor2 = lightingType.Methods.FirstOrDefault(m =>
            m.Name == "GetColor" && m.Parameters.Count == 2
            && m.Parameters[0].ParameterType.FullName == "System.Int32"
            && m.Parameters[1].ParameterType.FullName == "System.Int32"
            && m.HasBody);
        FieldDefinition mainGameMenu = mainType.Fields.First(f => f.Name == "gameMenu");
        MethodReference fastGetColorRef = mod.ImportReference(helpersType.Methods.First(m => m.Name == "TryFastGetColorPacked" && m.Parameters.Count == 12));
        if (getColor2 != null)
        {
            var body = getColor2.Body;
            body.SimplifyMacros();
            body.InitLocals = true;
            var vEngine = new VariableDefinition(lightEngineType);
            var vMap = new VariableDefinition(lightMapType);
            var vArr = new VariableDefinition(lmColors.FieldType);
            var pColors = new VariableDefinition(new PinnedType(new ByReferenceType(vec3Type)));
            var vPacked = new VariableDefinition(mod.TypeSystem.UInt32);
            var vOk = new VariableDefinition(mod.TypeSystem.Boolean);
            var vOutColor = new VariableDefinition(mod.ImportReference(colorDef));
            body.Variables.Add(vEngine);
            body.Variables.Add(vMap);
            body.Variables.Add(vArr);
            body.Variables.Add(pColors);
            body.Variables.Add(vPacked);
            body.Variables.Add(vOk);
            body.Variables.Add(vOutColor);

            ILProcessor il = body.GetILProcessor();
            Instruction origFirst = body.Instructions[0];
            var ins = new List<Instruction>
            {
                il.Create(OpCodes.Ldsfld, mainGameMenu),
                il.Create(OpCodes.Brtrue, origFirst),

                il.Create(OpCodes.Ldsfld, ltActiveEngine),
                il.Create(OpCodes.Isinst, lightEngineType),
                il.Create(OpCodes.Stloc, vEngine),
                il.Create(OpCodes.Ldloc, vEngine),
                il.Create(OpCodes.Brfalse, origFirst),

                il.Create(OpCodes.Ldloc, vEngine),
                il.Create(OpCodes.Ldfld, leActiveMap),
                il.Create(OpCodes.Stloc, vMap),
                il.Create(OpCodes.Ldloc, vMap),
                il.Create(OpCodes.Brfalse, origFirst),

                il.Create(OpCodes.Ldloc, vMap),
                il.Create(OpCodes.Ldfld, lmColors),
                il.Create(OpCodes.Stloc, vArr),
                il.Create(OpCodes.Ldloc, vArr),
                il.Create(OpCodes.Brfalse, origFirst),
                il.Create(OpCodes.Ldloc, vArr),
                il.Create(OpCodes.Ldlen),
                il.Create(OpCodes.Conv_I4),
                il.Create(OpCodes.Brfalse, origFirst),

                il.Create(OpCodes.Ldloc, vArr),
                il.Create(OpCodes.Ldc_I4_0),
                il.Create(OpCodes.Ldelema, vec3Type),
                il.Create(OpCodes.Stloc, pColors),

                il.Create(OpCodes.Ldloc, pColors),
                il.Create(OpCodes.Conv_I),
                il.Create(OpCodes.Ldloc, vArr),
                il.Create(OpCodes.Ldlen),
                il.Create(OpCodes.Conv_I4),
                il.Create(OpCodes.Ldloc, vMap),
                il.Create(OpCodes.Call, lmGetW),
                il.Create(OpCodes.Ldloc, vMap),
                il.Create(OpCodes.Call, lmGetH),
                il.Create(OpCodes.Ldloc, vEngine),
                il.Create(OpCodes.Ldflda, leActiveArea),
                il.Create(OpCodes.Ldfld, rectX),
                il.Create(OpCodes.Ldloc, vEngine),
                il.Create(OpCodes.Ldflda, leActiveArea),
                il.Create(OpCodes.Ldfld, rectY),
                il.Create(OpCodes.Ldloc, vEngine),
                il.Create(OpCodes.Ldflda, leActiveArea),
                il.Create(OpCodes.Ldfld, rectW),
                il.Create(OpCodes.Ldloc, vEngine),
                il.Create(OpCodes.Ldflda, leActiveArea),
                il.Create(OpCodes.Ldfld, rectH),
                il.Create(OpCodes.Ldarg_0),
                il.Create(OpCodes.Ldarg_1),
                il.Create(OpCodes.Call, ltGetGlobalBrightness),
                il.Create(OpCodes.Ldc_R4, 255f),
                il.Create(OpCodes.Mul),
                il.Create(OpCodes.Ldloca, vPacked),
                il.Create(OpCodes.Call, fastGetColorRef),
                il.Create(OpCodes.Stloc, vOk),

                il.Create(OpCodes.Ldc_I4_0),
                il.Create(OpCodes.Conv_U),
                il.Create(OpCodes.Stloc, pColors),

                il.Create(OpCodes.Ldloc, vOk),
                il.Create(OpCodes.Brfalse, origFirst),

                il.Create(OpCodes.Ldloca, vOutColor),
                il.Create(OpCodes.Initobj, mod.ImportReference(colorDef)),
                il.Create(OpCodes.Ldloca, vOutColor),
                il.Create(OpCodes.Ldloc, vPacked),
                il.Create(OpCodes.Call, colorSetPacked),
                il.Create(OpCodes.Ldloc, vOutColor),
                il.Create(OpCodes.Ret),
            };
            foreach (Instruction i in ins) il.InsertBefore(origFirst, i);
            body.OptimizeMacros();
            Console.WriteLine("  tModLoader.dll: Lighting.GetColor(x, y) -> AOT ARM64 fast path (TryFastGetColorPacked)");
        }
    }

    private static void AppendTrim(MethodDefinition method, MethodReference trimRef, string stageName)
    {
        if (!method.HasBody) return;
        method.Body.SimplifyMacros();
        ILProcessor il = method.Body.GetILProcessor();
        foreach (Instruction ret in method.Body.Instructions.Where(x => x.OpCode == OpCodes.Ret).ToList())
        {
            // Mutate ret in-place so any branch targeting ret runs the trim call first.
            ret.OpCode = OpCodes.Ldstr;
            ret.Operand = stageName;
            Instruction call = il.Create(OpCodes.Call, trimRef);
            Instruction newRet = il.Create(OpCodes.Ret);
            il.InsertAfter(ret, call);
            il.InsertAfter(call, newRet);
        }
        method.Body.OptimizeMacros();
    }

    private static void AppendVoidCall(MethodDefinition method, MethodReference target)
    {
        if (!method.HasBody) return;
        method.Body.SimplifyMacros();
        ILProcessor il = method.Body.GetILProcessor();
        foreach (Instruction ret in method.Body.Instructions.Where(x => x.OpCode == OpCodes.Ret).ToList())
        {
            ret.OpCode = OpCodes.Call;
            ret.Operand = target;
            il.InsertAfter(ret, il.Create(OpCodes.Ret));
        }
        method.Body.OptimizeMacros();
    }

    private static bool IsLdargSlot(Instruction ins, MethodDefinition method, int ilSlot)
    {
        if (ins.OpCode == OpCodes.Ldarg_0) return ilSlot == 0;
        if (ins.OpCode == OpCodes.Ldarg_1) return ilSlot == 1;
        if (ins.OpCode == OpCodes.Ldarg_2) return ilSlot == 2;
        if (ins.OpCode == OpCodes.Ldarg_3) return ilSlot == 3;
        if ((ins.OpCode == OpCodes.Ldarg || ins.OpCode == OpCodes.Ldarg_S) && ins.Operand is ParameterDefinition p)
        {
            int slot = method.HasThis ? (p == method.Body.ThisParameter ? 0 : p.Index + 1) : p.Index;
            return slot == ilSlot;
        }
        return false;
    }

    private static bool IsLdlocVar(Instruction ins, out VariableDefinition? varDef)
    {
        if ((ins.OpCode == OpCodes.Ldloc || ins.OpCode == OpCodes.Ldloc_S) && ins.Operand is VariableDefinition v)
        {
            varDef = v;
            return true;
        }
        varDef = null;
        return false;
    }

    private static IEnumerable<TypeDefinition> GetAllTypes(ModuleDefinition mod)
    {
        foreach (TypeDefinition t in mod.Types)
        {
            yield return t;
            foreach (TypeDefinition nt in GetNestedTypes(t))
                yield return nt;
        }
    }

    private static IEnumerable<TypeDefinition> GetNestedTypes(TypeDefinition parent)
    {
        foreach (TypeDefinition n in parent.NestedTypes)
        {
            yield return n;
            foreach (TypeDefinition nn in GetNestedTypes(n))
                yield return nn;
        }
    }
}
