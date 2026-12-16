using System.Collections.Concurrent;
using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.InteropServices;
using MonoMod.Core;
using MonoMod.Utils;

namespace TMLMono.GameFixes;

/// <summary>
/// MonoMod.Core IDetourFactory backed by StS2Mono/SVMono's dual-mode
/// mono_interp_redirect_method(from, to) so MonoMod.RuntimeDetour (Hook, ILHook,
/// On.*, IL.*) and Harmony both work on iOS arm64 without JIT or RWX code pages.
/// </summary>
public sealed class InterpDetourFactory : IDetourFactory
{
    [DllImport("libcoreclr", EntryPoint = "mono_interp_redirect_method")]
    internal static extern int RedirectMethod(IntPtr from, IntPtr to);

    private static readonly MethodInfo? CreateDynMethod =
        typeof(DynamicMethod).GetMethod("CreateDynMethod", BindingFlags.Instance | BindingFlags.NonPublic);

    private static readonly FieldInfo? DynamicMethodHandle =
        typeof(DynamicMethod).GetField("_mhandle", BindingFlags.Instance | BindingFlags.NonPublic);

    // Keep source/target MethodBase instances alive while redirected so Mono does not
    // collect DynamicMethod metadata referenced by an active InterpMethod->redirect.
    internal static readonly ConcurrentDictionary<IntPtr, (MethodBase Source, MethodBase Target)> ActivePins = new();

    public bool SupportsNativeDetourOrigEntrypoint => false;

    public ICoreDetour CreateDetour(CreateDetourRequest request)
    {
        ArgumentNullException.ThrowIfNull(request);
        var detour = new InterpCoreDetour(request.Source, request.Target, request.CreateSourceCloneIfNotILClone);
        if (request.ApplyByDefault)
            detour.Apply();
        return detour;
    }

    public ICoreNativeDetour CreateNativeDetour(CreateNativeDetourRequest request)
    {
        throw new NotSupportedException("Native pointer detours are unsupported on iOS without JIT.");
    }

    internal static IntPtr GetRuntimeMethodHandle(MethodBase method)
    {
        if (method is DynamicMethod dyn)
        {
            if (CreateDynMethod == null || DynamicMethodHandle == null)
                throw new NotSupportedException("Runtime DynamicMethod lacks CreateDynMethod/_mhandle.");
            CreateDynMethod.Invoke(dyn, null);
            object? val = DynamicMethodHandle.GetValue(dyn);
            if (val is RuntimeMethodHandle rmh)
                return rmh.Value;
            if (val is IntPtr ptr)
                return ptr;
            throw new NotSupportedException($"Unexpected DynamicMethod._mhandle type: {val?.GetType().FullName ?? "null"}");
        }
        return method.MethodHandle.Value;
    }

    internal static string Describe(MethodBase method) =>
        method.DeclaringType == null ? method.Name : $"{method.DeclaringType.FullName}.{method.Name}";

    private sealed class InterpCoreDetour : ICoreDetourWithClone
    {
        private readonly IntPtr fromHandle;
        private readonly IntPtr toHandle;
        private DynamicMethodDefinition? cloneDmd;
        private MethodInfo? cloneMethod;
        private readonly bool createClone;
        private bool applied;

        public MethodBase Source { get; }
        public MethodBase Target { get; }
        public bool IsApplied => applied;

        public InterpCoreDetour(MethodBase source, MethodBase target, bool createSourceClone)
        {
            Source = source ?? throw new ArgumentNullException(nameof(source));
            Target = target ?? throw new ArgumentNullException(nameof(target));
            createClone = createSourceClone;
            fromHandle = GetRuntimeMethodHandle(source);
            toHandle = GetRuntimeMethodHandle(target);
        }

        public DynamicMethodDefinition? SourceMethodCloneIL
        {
            get
            {
                if (!createClone)
                    return null;
                EnsureClone();
                return cloneDmd;
            }
        }

        public MethodInfo? SourceMethodClone
        {
            get
            {
                if (!createClone)
                    return null;
                EnsureClone();
                return cloneMethod;
            }
        }

        private void EnsureClone()
        {
            if (cloneMethod != null)
                return;
            try
            {
                cloneDmd ??= new DynamicMethodDefinition(Source);
                cloneMethod = cloneDmd.Generate();
            }
            catch (Exception ex)
            {
                Console.WriteLine($"[TMLMono] SourceMethodCloneIL failed for {Describe(Source)}: {ex.Message}");
                throw;
            }
        }

        public void Apply()
        {
            if (applied)
                return;
            int rc = RedirectMethod(fromHandle, toHandle);
            if (rc != 0)
            {
                throw new NotSupportedException(
                    $"mono_interp_redirect_method failed (rc={rc}) for {Describe(Source)} -> {Describe(Target)} (AOT methods cannot be redirected without JIT).");
            }
            ActivePins[fromHandle] = (Source, Target);
            applied = true;
        }

        public void Undo()
        {
            if (!applied)
                return;
            _ = RedirectMethod(fromHandle, IntPtr.Zero);
            ActivePins.TryRemove(fromHandle, out _);
            applied = false;
        }

        public void Dispose()
        {
            Undo();
            cloneDmd?.Dispose();
            cloneDmd = null;
        }
    }
}
