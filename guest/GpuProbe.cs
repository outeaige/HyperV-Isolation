// Guest-only, x64, .NET Framework 4.5+. No graphics API is called on import.
// Binds the selected DXGI hardware adapter. Never falls back to WARP or another vendor.
using System;
using System.Text;
using System.Runtime.InteropServices;
[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
namespace Hvi {
    public sealed class GpuResult {
        public string Adapter = "";
        public string DirectCompute = "NotMatched";
        public string Cuda = "NotRun";
    }

    public static class GpuProbe {
        const int Count = 256, Bytes = Count * 4;
        static readonly IntPtr Zero = IntPtr.Zero;

        // Native layouts and interface indices follow Microsoft's dxgi.h and d3d11.h.
        [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
        struct Desc {
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string Name;
            public uint Vendor, Device, Subsystem, Revision;
            public UIntPtr Vram, Dedicated, Shared;
            public long Luid;
            public uint Flags;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct BufferDesc { public uint Size, Usage, Bind, Cpu, Misc, Stride; }
        [StructLayout(LayoutKind.Sequential)]
        struct ViewDesc { public uint Format, Kind, First, Length, Flags; }
        [StructLayout(LayoutKind.Sequential)]
        struct Mapping { public IntPtr Data; public uint Row, Depth; }

        [DllImport("dxgi.dll", ExactSpelling=true)]
        static extern int CreateDXGIFactory1(ref Guid iid, out IntPtr factory);
        [DllImport("d3d11.dll", ExactSpelling=true)]
        static extern int D3D11CreateDevice(IntPtr adapter, uint driver, IntPtr sw, uint flags, uint[] levels,
            uint count, uint sdk, out IntPtr device, out uint chosen, out IntPtr context);
        [DllImport("d3dcompiler_47.dll", CharSet=CharSet.Ansi, ExactSpelling=true)]
        static extern int D3DCompile(byte[] source, UIntPtr length, IntPtr file, IntPtr defines, IntPtr include,
            string entry, string target, uint flags, uint other, out IntPtr blob, out IntPtr errors);

        // All interfaces are local COM interfaces on Windows x64.
        delegate int EnumAdapter(IntPtr obj, uint index, out IntPtr adapter);
        delegate int GetDesc(IntPtr obj, out Desc desc);
        delegate IntPtr Data(IntPtr obj);
        delegate UIntPtr Size(IntPtr obj);
        delegate int Shader(IntPtr obj, IntPtr code, UIntPtr length, IntPtr link, out IntPtr shader);
        delegate int Buffer(IntPtr obj, ref BufferDesc desc, IntPtr init, out IntPtr buffer);
        delegate int View(IntPtr obj, IntPtr resource, ref ViewDesc desc, out IntPtr view);
        delegate void SetView(IntPtr obj, uint first, uint count, ref IntPtr view, IntPtr counters);
        delegate void SetShader(IntPtr obj, IntPtr shader, IntPtr classes, uint count);
        delegate void Dispatch(IntPtr obj, uint x, uint y, uint z);
        delegate void CopyResource(IntPtr obj, IntPtr target, IntPtr source);
        delegate int Map(IntPtr obj, IntPtr resource, uint sub, uint access, uint flags, out Mapping data);
        delegate void Unmap(IntPtr obj, IntPtr resource, uint sub);
        static T Slot<T>(IntPtr obj, int index) where T:class {
            if (obj == Zero) throw new InvalidOperationException();
            IntPtr fn = Marshal.ReadIntPtr(Marshal.ReadIntPtr(obj), index * IntPtr.Size);
            return (T)(object)Marshal.GetDelegateForFunctionPointer(fn, typeof(T));
        }
        static void Release(IntPtr ptr) { if (ptr != Zero) Marshal.Release(ptr); }
        static void Hr(int status) { if (status < 0) Marshal.ThrowExceptionForHR(status); }
        public static bool LayoutOK() {
            return IntPtr.Size == 8 && Marshal.SizeOf(typeof(Desc)) == 312 &&
                Marshal.OffsetOf(typeof(Desc), "Luid").ToInt32() == 296 &&
                Marshal.SizeOf(typeof(BufferDesc)) == 24 && Marshal.SizeOf(typeof(ViewDesc)) == 20 &&
                Marshal.SizeOf(typeof(Mapping)) == 16;
        }
        public static bool Matches(uint vendor, uint device, uint foundVendor, uint foundDevice, uint flags) {
            return (vendor==0x10DE || vendor==0x1002 || vendor==0x8086) && device!=0 &&
                vendor==foundVendor && device==foundDevice && (flags & 3u)==0;
        }
        public static bool Correct(int[] results) {
            if (results==null || results.Length!=Count) return false;
            for (int i=0; i<Count; i++) if (results[i] != i*17 + 123) return false;
            return true;
        }
        static bool Direct(IntPtr adapter) {
            IntPtr device=Zero, ctx=Zero, code=Zero, errors=Zero, shader=Zero;
            IntPtr output=Zero, view=Zero, staging=Zero;
            try {
                uint level;
                Hr(D3D11CreateDevice(adapter,0,Zero,0,new uint[]{0xb000},1,7,out device,out level,out ctx));
                byte[] src=Encoding.ASCII.GetBytes(
                    "RWStructuredBuffer<uint> dst : register(u0); [numthreads(64,1,1)] " +
                    "void main(uint3 id : SV_DispatchThreadID){dst[id.x]=id.x*17u+123u;}");
                Hr(D3DCompile(src,(UIntPtr)src.Length,Zero,Zero,Zero,"main","cs_5_0",0,0,out code,out errors));
                Hr(Slot<Shader>(device,18)(device,Slot<Data>(code,3)(code),Slot<Size>(code,4)(code),Zero,out shader));
                BufferDesc outputDesc=new BufferDesc{ Size=Bytes, Bind=128, Misc=64, Stride=4 };
                BufferDesc cpuDesc=new BufferDesc{ Size=Bytes, Usage=3, Cpu=0x20000 };
                ViewDesc uav=new ViewDesc{ Kind=1, Length=Count };
                Hr(Slot<Buffer>(device,3)(device,ref outputDesc,Zero,out output));
                Hr(Slot<Buffer>(device,3)(device,ref cpuDesc,Zero,out staging));
                Hr(Slot<View>(device,8)(device,output,ref uav,out view));
                Slot<SetView>(ctx,68)(ctx,0,1,ref view,Zero);
                Slot<SetShader>(ctx,69)(ctx,shader,Zero,0);
                Slot<Dispatch>(ctx,41)(ctx,Count/64,1,1);
                IntPtr none=Zero;
                Slot<SetView>(ctx,68)(ctx,0,1,ref none,Zero);
                Slot<CopyResource>(ctx,47)(ctx,staging,output);
                Mapping map;
                Hr(Slot<Map>(ctx,14)(ctx,staging,0,1,0,out map));
                try {
                    int[] values=new int[Count];
                    Marshal.Copy(map.Data,values,0,Count);
                    return Correct(values);
                } finally { Slot<Unmap>(ctx,15)(ctx,staging,0); }
            } finally {
                Release(view); Release(output); Release(staging); Release(shader);
                Release(code); Release(errors); Release(ctx); Release(device);
            }
        }

        public static GpuResult Run(uint vendor, uint device) {
            GpuResult report=new GpuResult();
            if (!LayoutOK()) { report.DirectCompute="WrongRuntime"; return report; }
            IntPtr factory=Zero, selected=Zero;
            long luid=0;
            try {
                // IID_IDXGIFactory1 from the Windows SDK.
                Guid id=new Guid("770aae78f26f4dbaa829253c83d1b387");
                Hr(CreateDXGIFactory1(ref id,out factory));
                for (uint i=0; i<64; i++) {
                    IntPtr adapter=Zero;
                    int hr=Slot<EnumAdapter>(factory,12)(factory,i,out adapter);
                    if ((uint)hr==0x887A0002u) break;
                    Hr(hr);
                    try {
                        Desc d;
                        Hr(Slot<GetDesc>(adapter,10)(adapter,out d));
                        if (!Matches(vendor,device,d.Vendor,d.Device,d.Flags)) continue;
                        if (selected!=Zero) { report.DirectCompute="Ambiguous"; return report; }
                        report.Adapter=d.Name;
                        luid=d.Luid;
                        selected=adapter;
                        adapter=Zero;
                    } finally { Release(adapter); }
                }
                if (selected==Zero) return report;
                try { report.DirectCompute=Direct(selected) ? "Passed" : "WrongResult"; }
                catch (Exception e) { report.DirectCompute="D3D_" + e.HResult.ToString("X8"); }
                if (vendor==0x10de) {
                    try { report.Cuda=ComputeCuda(luid); }
                    catch (DllNotFoundException) { report.Cuda="DriverUnavailable"; }
                    catch (EntryPointNotFoundException) { report.Cuda="MissingEntryPoint"; }
                    catch (Exception e) { report.Cuda="CUDA_" + e.HResult.ToString("X8"); }
                } else report.Cuda="NotApplicable";
                return report;
            } catch (Exception e) {
                report.DirectCompute="DXGI_" + e.HResult.ToString("X8");
                return report;
            } finally { Release(selected); Release(factory); }
        }

        // CUDA is optional and independent of the DirectCompute result.
        // Bind only to the CUDA device whose Windows LUID matches the selected DXGI adapter.
        const string NV="nvcuda.dll";
        [DllImport(NV,ExactSpelling=true)] static extern int cuInit(uint flags);
        [DllImport(NV,ExactSpelling=true)] static extern int cuDeviceGetCount(out int count);
        [DllImport(NV,ExactSpelling=true)] static extern int cuDeviceGet(out int dev,int index);
        [DllImport(NV,ExactSpelling=true)] static extern int cuDeviceGetLuid(out long luid,out uint mask,int device);
        [DllImport(NV,ExactSpelling=true)] static extern int cuDevicePrimaryCtxRetain(out IntPtr ctx,int device);
        [DllImport(NV,ExactSpelling=true)] static extern int cuDevicePrimaryCtxRelease_v2(int device);
        [DllImport(NV,ExactSpelling=true)] static extern int cuCtxPushCurrent_v2(IntPtr ctx);
        [DllImport(NV,ExactSpelling=true)] static extern int cuCtxPopCurrent_v2(out IntPtr ctx);
        [DllImport(NV,ExactSpelling=true)] static extern int cuModuleLoadData(out IntPtr module, byte[] data);
        [DllImport(NV,ExactSpelling=true)] static extern int cuModuleGetFunction(out IntPtr fn,IntPtr module,string name);
        [DllImport(NV,ExactSpelling=true)] static extern int cuModuleUnload(IntPtr module);
        [DllImport(NV,ExactSpelling=true)] static extern int cuMemAlloc_v2(out ulong ptr,UIntPtr bytes);
        [DllImport(NV,ExactSpelling=true)] static extern int cuMemFree_v2(ulong ptr);
        [DllImport(NV,ExactSpelling=true)] static extern int cuLaunchKernel(IntPtr fn,
            uint gx,uint gy,uint gz,uint bx,uint by,uint bz,uint shared,IntPtr stream,IntPtr[] args,IntPtr extra);
        [DllImport(NV,ExactSpelling=true)] static extern int cuMemcpyDtoH_v2([Out]int[] dst, ulong src, UIntPtr bytes);
        static string ComputeCuda(long expectedLuid) {
            int total;
            if (cuInit(0)!=0 || cuDeviceGetCount(out total)!=0 || total<1) return "NoCudaDevice";
            int dev=-1;
            for (int i=0; i<total; i++) {
                int d;
                long luid;
                uint mask;
                if (cuDeviceGet(out d,i)!=0 || cuDeviceGetLuid(out luid,out mask,d)!=0 ||
                    expectedLuid==0 || luid!=expectedLuid || mask==0) continue;
                if (dev!=-1) return "Ambiguous";
                dev=d;
            }
            if (dev<0) return "LuidNotMatched";
            IntPtr ctx;
            if (cuDevicePrimaryCtxRetain(out ctx,dev)!=0) return "ContextUnavailable";
            bool pushed=false;
            IntPtr mod=Zero, arg=Zero;
            ulong dst=0;
            try {
                if (cuCtxPushCurrent_v2(ctx)!=0) return "ContextPushFailed";
                pushed=true;
                const string ptx=".version 6.4\n.target sm_52\n.address_size 64\n"+
                    ".visible .entry hvi(.param .u64 dst){\n.reg .u32 i,n;\n.reg .u64 p,off;\n"+
                    "ld.param.u64 p,[dst]; mov.u32 i,%tid.x; mul.wide.u32 off,i,4; add.u64 p,p,off;\n"+
                    "mul.lo.u32 n,i,17; add.u32 n,n,123; st.global.u32 [p],n; ret;\n}\n\0";
                IntPtr fn;
                if (cuModuleLoadData(out mod,Encoding.ASCII.GetBytes(ptx))!=0 ||
                    cuModuleGetFunction(out fn,mod,"hvi")!=0) return "PtxUnavailable";
                if (cuMemAlloc_v2(out dst,(UIntPtr)Bytes)!=0) return "AllocationFailed";
                arg=Marshal.AllocHGlobal(8);
                Marshal.WriteInt64(arg,unchecked((long)dst));
                if (cuLaunchKernel(fn,1,1,1,Count,1,1,0,Zero,new IntPtr[]{arg},Zero)!=0) return "LaunchFailed";
                int[] values=new int[Count];
                if (cuMemcpyDtoH_v2(values,dst,(UIntPtr)Bytes)!=0) return "ReadbackFailed";
                return Correct(values) ? "Passed" : "WrongResult";
            } finally {
                if (arg!=Zero) Marshal.FreeHGlobal(arg);
                if (dst!=0) cuMemFree_v2(dst);
                if (mod!=Zero) cuModuleUnload(mod);
                if (pushed) cuCtxPopCurrent_v2(out ctx);
                cuDevicePrimaryCtxRelease_v2(dev);
            }
        }
    }
}
