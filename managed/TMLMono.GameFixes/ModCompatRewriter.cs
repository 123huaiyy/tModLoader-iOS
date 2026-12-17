using System.Security.Cryptography;
using System.Text.Json;
using Mono.Cecil;
using Mono.Cecil.Cil;
using Mono.Cecil.Rocks;
using MethodBody = Mono.Cecil.Cil.MethodBody;

namespace TMLMono.GameFixes;

public sealed class CompatRewriteResult
{
    public string LoadedPath { get; set; } = "";
    public bool WasRewritten { get; set; }
    public bool FromCache { get; set; }
    public int RewriteCount { get; set; }
    public List<string> Actions { get; set; } = new();
    public List<string> Warnings { get; set; } = new();
}

/// <summary>
/// On-device Mono.Cecil pre-load auto-compatibility rewriter for tModLoader .tmod mod DLLs.
/// Writes rewritten DLLs under /Documents/mods/.tmlcompat_cache/ so:
///   1) Mono 9 interpreter sees /Documents/mods/ (enabling IsDynamicCodeCompiled=true + C drift adapter);
///   2) Windows/Linux/macOS desktop P/Invokes and Console calls are safely stubbed;
///   3) 0Harmony references unify to our Mono-interpreter-patched 0Harmony 2.4.2;
///   4) Legacy Ionic.Zip.Reduced assembly references map to DotNetZip 1.16.0.0;
///   5) Process.Start safely routes URLs to UIKit instead of crashing on iOS;
///   6) Results are SHA-256 cached for near-instant subsequent launches.
/// </summary>
public static class ModCompatRewriter
{
    public const int EngineVersion = 2;

    private static readonly HashSet<string> SafeDesktopPInvokeModules = new(StringComparer.OrdinalIgnoreCase)
    {
        "user32", "winmm", "shell32", "dwmapi", "gdi32", "uxtheme", "shlwapi",
        "advapi32", "comdlg32", "ole32", "oleaut32", "psapi", "dbghelp", "imm32",
        "shcore", "ntdll", "version", "wininet", "comctl32", "pdh",
        "dxgi", "d3d11", "d3d9", "d3dcompiler_47", "d3dcompiler_43",
        "xinput1_4", "xinput1_3", "xinput9_1_0",
        "steam_api", "steam_api64", "libsteam_api", "rail_api",
        "cuesdk_2015", "cuesdk.x64_2019", "logitechengineswrapper", "logitechledengineswrapper", "rzchromasdk", "rzchromasdk64",
        "nfd", "relogic.native",
        "appkit", "carbon", "applicationservices", "coreservices", "cocoa",
        "libx11", "libxext", "libxfixes", "libxi", "libxrandr", "libxcb",
        "libwayland-client", "libgtk-3", "libgtk-4", "libgdk-3", "libgdk_pixbuf-2.0",
        "libglib-2.0", "libgio-2.0", "libgobject-2.0", "libdbus-1", "libfontconfig",
    };

    private static readonly HashSet<string> SafeKernel32Stubs = new(StringComparer.OrdinalIgnoreCase)
    {
        "GetConsoleWindow", "AllocConsole", "FreeConsole", "AttachConsole",
        "SetConsoleTitleA", "SetConsoleTitleW", "SetConsoleOutputCP", "SetConsoleCP",
        "GetStdHandle", "SetConsoleMode", "GetConsoleMode",
        "GetConsoleScreenBufferInfo", "SetConsoleTextAttribute",
        "OutputDebugStringA", "OutputDebugStringW", "SetProcessDpiAwareness",
        "SetProcessDpiAwarenessContext", "GetTickCount", "GetTickCount64",
        "SetDllDirectoryW", "SetDllDirectoryA", "AddDllDirectory", "SetDefaultDllDirectories",
        "GetModuleHandleW", "GetModuleHandleA", "GetModuleHandleEx", "LoadLibraryW", "LoadLibraryA", "LoadLibrary",
        "FreeLibrary", "GetProcAddress", "GetCurrentThreadId", "GetCurrentProcessorNumber",
        "SetThreadExecutionState", "SetThreadAffinityMask", "SetThreadIdealProcessor",
        "GlobalMemoryStatusEx", "GlobalLock", "GlobalSize", "GlobalUnlock", "SetErrorMode",
    };

    public static CompatRewriteResult PrepareAssemblyFromBytes(string modId, string fileName, byte[] rawBytes)
    {
        var result = new CompatRewriteResult();
        if (rawBytes == null || rawBytes.Length == 0)
            return result;

        string safeMod = SanitizePathSegment(string.IsNullOrWhiteSpace(modId) ? "Mod" : modId);
        string safeFile = SanitizePathSegment(string.IsNullOrWhiteSpace(fileName) ? $"{safeMod}.dll" : Path.GetFileName(fileName));
        if (!safeFile.EndsWith(".dll", StringComparison.OrdinalIgnoreCase))
            safeFile += ".dll";

        string hash = Convert.ToHexString(SHA256.HashData(rawBytes)).Substring(0, 16).ToLowerInvariant();
        string autoTag = ModControlStore.IsAutoCompatEnabled ? "ac1" : "ac0";
        string cacheDir = Path.Combine(ModControlStore.CompatCacheDir, safeMod, $"{hash}_e{EngineVersion}_{autoTag}");
        string cachedDll = Path.Combine(cacheDir, safeFile);
        string cachedMeta = cachedDll + ".compat.json";

        if (File.Exists(cachedDll) && File.Exists(cachedMeta))
        {
            try
            {
                var saved = JsonSerializer.Deserialize<CompatRewriteResult>(File.ReadAllText(cachedMeta));
                if (saved != null)
                {
                    saved.LoadedPath = cachedDll;
                    saved.FromCache = true;
                    return saved;
                }
            }
            catch { }
        }

        Directory.CreateDirectory(cacheDir);
        if (!ModControlStore.IsAutoCompatEnabled)
        {
            File.WriteAllBytes(cachedDll, rawBytes);
            result.LoadedPath = cachedDll;
            File.WriteAllText(cachedMeta, JsonSerializer.Serialize(result));
            return result;
        }

        try
        {
            using var ms = new MemoryStream(rawBytes, writable: false);
            using var resolver = new TolerantAssemblyResolver();
            resolver.AddSearchDirectory(ModControlStore.DotnetDir);
            resolver.AddSearchDirectory(AppContext.BaseDirectory);

            using var asm = AssemblyDefinition.ReadAssembly(ms, new ReaderParameters
            {
                AssemblyResolver = resolver,
                InMemory = true,
                ReadSymbols = false,
            });

            ModuleDefinition mod = asm.MainModule;
            int edits = 0;

            // 1. Unify 0Harmony & Ionic.Zip.Reduced assembly references
            foreach (AssemblyNameReference ar in mod.AssemblyReferences)
            {
                if (string.Equals(ar.Name, "0Harmony", StringComparison.OrdinalIgnoreCase) &&
                    ar.Version != new Version(2, 4, 2, 0))
                {
                    ar.Version = new Version(2, 4, 2, 0);
                    result.Actions.Add("统一 0Harmony 引用至 2.4.2.0");
                    edits++;
                }
                else if (string.Equals(ar.Name, "Ionic.Zip.Reduced", StringComparison.OrdinalIgnoreCase))
                {
                    ar.Name = "DotNetZip";
                    ar.Version = new Version(1, 16, 0, 0);
                    ar.PublicKeyToken = null;
                    result.Actions.Add("映射 Ionic.Zip.Reduced -> DotNetZip");
                    edits++;
                }
            }

            // 2. Replace desktop P/Invokes, Console calls, Process.Start
            TypeDefinition stubs = LoadStubsType(resolver);
            var stubMethods = BuildStubLookup(mod, stubs);
            int pinvokeStubbed = 0;
            int processStubbed = 0;
            int consoleStubbed = 0;

            var stubbedPInvokeMethods = new Dictionary<MethodDefinition, MethodReference>();
            foreach (TypeDefinition t in AllTypes(mod))
            {
                foreach (MethodDefinition m in t.Methods)
                {
                    if (m.HasPInvokeInfo && m.PInvokeInfo != null && IsSafeDesktopPInvoke(m.PInvokeInfo.Module?.Name, m.PInvokeInfo.EntryPoint ?? m.Name))
                    {
                        MethodReference? replacement = GetDefaultStubForSignature(mod, stubs, m.ReturnType);
                        if (replacement != null)
                        {
                            stubbedPInvokeMethods[m] = replacement;
                        }
                    }
                }
            }

            foreach (TypeDefinition t in AllTypes(mod))
            {
                foreach (MethodDefinition m in t.Methods)
                {
                    if (stubbedPInvokeMethods.TryGetValue(m, out MethodReference? selfStub))
                    {
                        ReplaceBodyWithStub(m, selfStub);
                        pinvokeStubbed++;
                        edits++;
                        continue;
                    }

                    if (!m.HasBody)
                        continue;

                    bool changed = false;
                    var body = m.Body;
                    body.SimplifyMacros();
                    ILProcessor il = body.GetILProcessor();

                    for (int i = 0; i < body.Instructions.Count; i++)
                    {
                        Instruction ins = body.Instructions[i];
                        if ((ins.OpCode != OpCodes.Call && ins.OpCode != OpCodes.Callvirt) || ins.Operand is not MethodReference mr)
                            continue;

                        if (mr.Resolve() is MethodDefinition targetDef && stubbedPInvokeMethods.TryGetValue(targetDef, out MethodReference? stubRef))
                        {
                            InsertArgPops(il, ins, mr);
                            ins.OpCode = OpCodes.Call;
                            ins.Operand = stubRef;
                            pinvokeStubbed++;
                            edits++;
                            changed = true;
                            continue;
                        }

                        if (mr.DeclaringType?.FullName == "System.Diagnostics.Process")
                        {
                            MethodReference? procTarget = mr.Name switch
                            {
                                "Start" when mr.Parameters.Count == 1 && mr.Parameters[0].ParameterType.FullName == "System.Diagnostics.ProcessStartInfo"
                                    => stubMethods["SafeProcessStart"],
                                "Start" when mr.Parameters.Count == 1 && mr.Parameters[0].ParameterType.FullName == "System.String"
                                    => stubMethods["SafeProcessStartFileName"],
                                "Start" when mr.Parameters.Count == 2 && mr.Parameters[0].ParameterType.FullName == "System.String" && mr.Parameters[1].ParameterType.FullName == "System.String"
                                    => stubMethods["SafeProcessStartFileNameArgs"],
                                "GetProcesses" when mr.Parameters.Count == 0
                                    => stubMethods["SafeGetProcesses"],
                                "Refresh" when mr.Parameters.Count == 0
                                    => stubMethods["NoOpProcessRefresh"],
                                "set_PriorityClass" when mr.Parameters.Count == 1
                                    => stubMethods["NoOpSetProcessPriority"],
                                "get_WorkingSet64" or "get_PrivateMemorySize64" or "get_VirtualMemorySize64"
                                    or "get_PagedMemorySize64" or "get_PeakWorkingSet64"
                                    or "get_PeakPagedMemorySize64" or "get_PeakVirtualMemorySize64"
                                    when mr.Parameters.Count == 0
                                    => stubMethods["SafeGetProcessMemoryBytes"],
                                _ => null,
                            };
                            if (procTarget != null)
                            {
                                ins.OpCode = OpCodes.Call;
                                ins.Operand = procTarget;
                                processStubbed++;
                                edits++;
                                changed = true;
                            }
                        }
                        else if (mr.DeclaringType?.FullName == "System.Console")
                        {
                            MethodReference? consTarget = mr.Name switch
                            {
                                "set_Title" when mr.Parameters.Count == 1 => stubMethods["NoOpSetConsoleTitle"],
                                "get_WindowWidth" or "get_BufferWidth" when mr.Parameters.Count == 0 => stubMethods["SafeGetConsoleWindowWidth"],
                                "get_WindowHeight" or "get_BufferHeight" when mr.Parameters.Count == 0 => stubMethods["SafeGetConsoleWindowHeight"],
                                "ReadLine" when mr.Parameters.Count == 0 => stubMethods["SafeReadLine"],
                                "ReadKey" when mr.Parameters.Count == 0 => stubMethods["SafeReadKey0"],
                                "ReadKey" when mr.Parameters.Count == 1 => stubMethods["SafeReadKey"],
                                "get_ForegroundColor" or "get_BackgroundColor" when mr.Parameters.Count == 0 => stubMethods["SafeGetConsoleColor"],
                                "set_ForegroundColor" or "set_BackgroundColor" when mr.Parameters.Count == 1 => stubMethods["NoOpSetConsoleColor"],
                                "ResetColor" or "Clear" or "Beep" when mr.Parameters.Count == 0 => stubMethods["NoOpResetConsoleColor"],
                                "set_CursorVisible" when mr.Parameters.Count == 1 => stubMethods["NoOpBool"],
                                _ => null,
                            };
                            if (consTarget != null)
                            {
                                ins.OpCode = OpCodes.Call;
                                ins.Operand = consTarget;
                                consoleStubbed++;
                                edits++;
                                changed = true;
                            }
                        }
                    }

                    if (changed)
                        body.OptimizeMacros();
                }
            }

            if (pinvokeStubbed > 0) result.Actions.Add($"替换桌面原生 P/Invoke {pinvokeStubbed} 处");
            if (processStubbed > 0) result.Actions.Add($"安全路由 Process.Start {processStubbed} 处");
            if (consoleStubbed > 0) result.Actions.Add($"兼容 iOS Console API {consoleStubbed} 处");

            result.WasRewritten = edits > 0;
            result.RewriteCount = edits;

            string tempOut = cachedDll + ".tmp";
            asm.Write(tempOut);
            if (File.Exists(cachedDll))
                File.Delete(cachedDll);
            File.Move(tempOut, cachedDll);
            result.LoadedPath = cachedDll;
        }
        catch (Exception ex)
        {
            result.Warnings.Add($"AutoCompat 回退原始加载: {ex.Message}");
            File.WriteAllBytes(cachedDll, rawBytes);
            result.LoadedPath = cachedDll;
        }

        try
        {
            File.WriteAllText(cachedMeta, JsonSerializer.Serialize(result));
        }
        catch { }

        return result;
    }

    private static TypeDefinition LoadStubsType(BaseAssemblyResolver resolver)
    {
        string fixesPath = typeof(CompatDesktopStubs).Assembly.Location;
        if (string.IsNullOrEmpty(fixesPath) || !File.Exists(fixesPath))
            fixesPath = Path.Combine(ModControlStore.DotnetDir, "TMLMono.GameFixes.dll");
        var fixesAsm = AssemblyDefinition.ReadAssembly(fixesPath, new ReaderParameters { AssemblyResolver = resolver, InMemory = true });
        return fixesAsm.MainModule.GetType("TMLMono.GameFixes.CompatDesktopStubs")
            ?? throw new InvalidOperationException("CompatDesktopStubs not found");
    }

    private static Dictionary<string, MethodReference> BuildStubLookup(ModuleDefinition mod, TypeDefinition stubs)
    {
        var dict = new Dictionary<string, MethodReference>(StringComparer.Ordinal);
        foreach (MethodDefinition m in stubs.Methods)
        {
            if (m.IsStatic && m.IsPublic && !dict.ContainsKey(m.Name))
                dict[m.Name] = mod.ImportReference(m);
        }
        return dict;
    }

    private static bool IsSafeDesktopPInvoke(string? moduleName, string? entryName)
    {
        if (string.IsNullOrWhiteSpace(moduleName))
            return false;
        string m = Path.GetFileName(moduleName.Trim());
        if (m.EndsWith(".dll", StringComparison.OrdinalIgnoreCase))
            m = m[..^4];
        else if (m.EndsWith(".dylib", StringComparison.OrdinalIgnoreCase))
            m = m[..^6];
        else
        {
            int soIdx = m.IndexOf(".so", StringComparison.OrdinalIgnoreCase);
            if (soIdx > 0)
                m = m[..soIdx];
        }

        if (SafeDesktopPInvokeModules.Contains(m))
            return true;
        if (string.Equals(m, "kernel32", StringComparison.OrdinalIgnoreCase))
            return entryName != null && SafeKernel32Stubs.Contains(entryName);
        return false;
    }

    private static MethodReference? GetDefaultStubForSignature(ModuleDefinition mod, TypeDefinition stubs, TypeReference retType)
    {
        string full = retType.FullName;
        string? name = full switch
        {
            "System.Void" => "NoOpVoid",
            "System.Boolean" => "ReturnFalseBool",
            "System.Int32" or "System.UInt32" or "System.Int16" or "System.UInt16" or "System.Byte" or "System.SByte" => "ReturnZeroInt",
            "System.Int64" or "System.UInt64" => "ReturnZeroLong",
            "System.Single" => "ReturnZeroFloat",
            "System.Double" => "ReturnZeroDouble",
            "System.IntPtr" or "System.UIntPtr" => "ReturnZeroPtr",
            "System.String" => "ReturnEmptyString",
            _ => null,
        };
        if (name == null)
            return null;
        MethodDefinition? target = stubs.Methods.FirstOrDefault(m => m.Name == name);
        return target == null ? null : mod.ImportReference(target);
    }

    private static void InsertArgPops(ILProcessor il, Instruction before, MethodReference mr)
    {
        int totalArgs = mr.Parameters.Count + (mr.HasThis ? 1 : 0);
        for (int i = 0; i < totalArgs; i++)
            il.InsertBefore(before, il.Create(OpCodes.Pop));
    }

    private static void ReplaceBodyWithStub(MethodDefinition method, MethodReference stub)
    {
        // Clear PInvokeInfo BEFORE IsPInvokeImpl: Mono.Cecil's PInvokeInfo setter re-enables PInvokeImpl!
        method.PInvokeInfo = null;
        method.IsPInvokeImpl = false;
        method.ImplAttributes = MethodImplAttributes.IL | MethodImplAttributes.Managed;
        var body = new MethodBody(method);
        ILProcessor il = body.GetILProcessor();
        il.Emit(OpCodes.Call, stub);
        il.Emit(OpCodes.Ret);
        method.Body = body;
    }

    private static IEnumerable<TypeDefinition> AllTypes(ModuleDefinition mod)
    {
        foreach (TypeDefinition t in mod.Types)
        {
            yield return t;
            foreach (TypeDefinition nt in NestedTypes(t))
                yield return nt;
        }
    }

    private static IEnumerable<TypeDefinition> NestedTypes(TypeDefinition parent)
    {
        foreach (TypeDefinition nt in parent.NestedTypes)
        {
            yield return nt;
            foreach (TypeDefinition sub in NestedTypes(nt))
                yield return sub;
        }
    }

    private static string SanitizePathSegment(string input)
    {
        char[] invalid = Path.GetInvalidFileNameChars();
        char[] chars = input.Select(c => invalid.Contains(c) || c == '/' || c == '\\' ? '_' : c).ToArray();
        string cleaned = new string(chars).Trim('.');
        return string.IsNullOrWhiteSpace(cleaned) ? "mod" : cleaned;
    }

    private sealed class TolerantAssemblyResolver : DefaultAssemblyResolver
    {
        public override AssemblyDefinition? Resolve(AssemblyNameReference name, ReaderParameters parameters)
        {
            try
            {
                return base.Resolve(name, parameters);
            }
            catch
            {
                return null;
            }
        }
    }
}
