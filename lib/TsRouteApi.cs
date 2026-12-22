// TsRouteApi.cs —— Windows 路由表读写（IP Helper API v2）
//
// 为什么不用 netsh：
//   `netsh -f` 每条路由都是一次完整的命令行解析 + netsh 内部状态机，实测 3.2 ms/条；
//   6115 条（4288 IPv4 + 1827 IPv6）就要 20 s，再叠加 PowerShell 侧 Get-NetRoute 读整表
//   18.4 s，一轮 apply 接近 50 s。
//   直接 P/Invoke CreateIpForwardEntry2 / GetIpForwardTable2 后实测：
//     写 6115 条 1.52 s（IPv4 0.14 ms/条、IPv6 0.51 ms/条）
//     删 6115 条 0.85 s
//     读整表 4360 条 0.06 s
//
// 两个实测踩过的坑，改代码前务必读：
//   1) 老 API CreateIpForwardEntry（MIB_IPFORWARDROW，56 字节）要求 dwForwardMetric1 != 0，
//      传 0 返回 160 ERROR_BAD_ARGUMENTS。这里一律用 v2 的 MIB_IPFORWARD_ROW2（104 字节），
//      Metric=0 表示"由系统按接口度量算"，与 netsh 默认行为一致。
//   2) IPv6 link-local 下一跳（fe80::/10）必须把 SOCKADDR_INET 的 scope id（偏移 24）
//      设为出接口索引，否则写进去的路由不可用。
//   3) 删除时不要自己拼行，直接拿快照里的原始行去删（DeleteIpForwardEntry2 按整行匹配），
//      否则 metric / scope id 对不上会返回 1168 NOT_FOUND。

using System;
using System.Collections.Generic;
using System.Net;
using System.Runtime.InteropServices;
using System.Text;

public static class TsRoute
{
    // ---------------------------------------------------------------- P/Invoke

    const ushort AF_INET = 2;
    const ushort AF_INET6 = 23;
    const int ROW_SIZE = 104;           // sizeof(MIB_IPFORWARD_ROW2)，已用 Marshal.SizeOf 核对
    const uint PROTO_NETMGMT = 3;       // NL_ROUTE_PROTOCOL::RouteProtocolNetMgmt
    const uint ERR_ALREADY_EXISTS = 5010;   // ERROR_OBJECT_ALREADY_EXISTS
    const uint ERR_NOT_FOUND = 1168;        // ERROR_NOT_FOUND
    const uint ERR_BAD_PREFIX = 9999;       // 本地约定：前缀本身解析失败

    // SOCKADDR_INET 是 28 字节的 union；IPv4 用 F4，IPv6 用 A1..A4（16 字节地址）+ A5（scope id）
    [StructLayout(LayoutKind.Sequential, Size = 28)]
    internal struct SockaddrInet
    {
        public ushort Family;
        public ushort Port;
        public uint F4;
        public uint A1;
        public uint A2;
        public uint A3;
        public uint A4;
        public uint A5;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct IpAddressPrefix
    {
        public SockaddrInet Prefix;
        public byte PrefixLength;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct MibIpForwardRow2
    {
        public ulong InterfaceLuid;
        public uint InterfaceIndex;
        public IpAddressPrefix DestinationPrefix;
        public SockaddrInet NextHop;
        public byte SitePrefixLength;
        public uint ValidLifetime;
        public uint PreferredLifetime;
        public uint Metric;
        public uint Protocol;
        public byte Loopback;
        public byte AutoconfigureAddress;
        public byte Publish;
        public byte Immortal;
        public uint Age;
        public uint Origin;
    }

    [DllImport("iphlpapi.dll", SetLastError = true)]
    static extern uint CreateIpForwardEntry2(ref MibIpForwardRow2 pRoute);

    [DllImport("iphlpapi.dll", SetLastError = true)]
    static extern uint DeleteIpForwardEntry2(ref MibIpForwardRow2 pRoute);

    [DllImport("iphlpapi.dll")]
    static extern void InitializeIpForwardEntry(ref MibIpForwardRow2 pRoute);

    [DllImport("iphlpapi.dll", SetLastError = true)]
    static extern uint GetIpForwardTable2(ushort family, out IntPtr table);

    [DllImport("iphlpapi.dll")]
    static extern void FreeMibTable(IntPtr table);

    [DllImport("iphlpapi.dll", SetLastError = true)]
    static extern uint GetBestRoute2(IntPtr interfaceLuid, uint interfaceIndex, IntPtr sourceAddress,
        ref SockaddrInet destinationAddress, uint addressSortOptions,
        ref MibIpForwardRow2 bestRoute, ref SockaddrInet bestSourceAddress);

    // ---------------------------------------------------------------- 工具

    public static string ErrorText(uint rc)
    {
        switch (rc)
        {
            case 0: return "成功";
            case 5: return "拒绝访问（需要管理员）";
            case 87: return "参数无效";
            case 123: return "名称无效";
            case 160: return "参数无效（metric 不能为 0）";
            case 1168: return "路由不存在";
            case 1784: return "缓冲区无效";
            case 5010: return "路由已存在";
            case ERR_BAD_PREFIX: return "前缀无法解析";
            default: return "Win32 错误 " + rc;
        }
    }

    /// <summary>用于确认类型能加载、结构体布局没跑偏。</summary>
    public static string SelfTest()
    {
        int size = Marshal.SizeOf(typeof(MibIpForwardRow2));
        string state = (size == ROW_SIZE) ? "OK" : "结构体尺寸异常";
        return string.Format("IP Helper API v2 {0}（MIB_IPFORWARD_ROW2 = {1} 字节）", state, size);
    }

    static ushort Fam(string family)
    {
        return string.Equals(family, "IPv6", StringComparison.OrdinalIgnoreCase) ? (ushort)AF_INET6 : (ushort)AF_INET;
    }

    static void Bump(Dictionary<uint, int> d, uint key)
    {
        int n;
        d.TryGetValue(key, out n);
        d[key] = n + 1;
    }

    static bool ParsePrefix(string cidr, out byte[] addr, out int plen)
    {
        addr = null;
        plen = 0;
        if (string.IsNullOrEmpty(cidr)) return false;
        int slash = cidr.LastIndexOf('/');
        if (slash <= 0) return false;
        IPAddress ip;
        if (!IPAddress.TryParse(cidr.Substring(0, slash).Trim(), out ip)) return false;
        if (!int.TryParse(cidr.Substring(slash + 1).Trim(), out plen)) return false;
        addr = ip.GetAddressBytes();
        return plen >= 0 && plen <= addr.Length * 8;
    }

    static string Normalize(string cidr)
    {
        byte[] a;
        int plen;
        if (!ParsePrefix(cidr, out a, out plen)) return cidr;
        return new IPAddress(a).ToString() + "/" + plen;
    }

    static byte[] Bytes16(SockaddrInet s)
    {
        byte[] b = new byte[16];
        Array.Copy(BitConverter.GetBytes(s.A1), 0, b, 0, 4);
        Array.Copy(BitConverter.GetBytes(s.A2), 0, b, 4, 4);
        Array.Copy(BitConverter.GetBytes(s.A3), 0, b, 8, 4);
        Array.Copy(BitConverter.GetBytes(s.A4), 0, b, 12, 4);
        return b;
    }

    static string DstText(MibIpForwardRow2 r)
    {
        SockaddrInet s = r.DestinationPrefix.Prefix;
        if (s.Family == AF_INET)
        {
            uint v = s.F4;
            return string.Format("{0}.{1}.{2}.{3}/{4}",
                v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF,
                r.DestinationPrefix.PrefixLength);
        }
        return new IPAddress(Bytes16(s)).ToString() + "/" + r.DestinationPrefix.PrefixLength;
    }

    static string SockText(SockaddrInet s)
    {
        if (s.Family == AF_INET)
        {
            uint v = s.F4;
            return string.Format("{0}.{1}.{2}.{3}", v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF);
        }
        return new IPAddress(Bytes16(s)).ToString();
    }

    static string HopText(MibIpForwardRow2 r)
    {
        return SockText(r.NextHop);
    }

    static bool HopEquals(MibIpForwardRow2 r, string nextHop)
    {
        if (string.IsNullOrEmpty(nextHop)) return true;
        IPAddress a;
        if (!IPAddress.TryParse(nextHop, out a)) return false;
        byte[] want = a.GetAddressBytes();
        SockaddrInet s = r.NextHop;
        if (want.Length == 4)
        {
            return s.Family == AF_INET && s.F4 == BitConverter.ToUInt32(want, 0);
        }
        if (s.Family != AF_INET6) return false;
        byte[] got = Bytes16(s);
        for (int i = 0; i < 16; i++) { if (got[i] != want[i]) return false; }
        return true;
    }

    static List<MibIpForwardRow2> Snapshot(ushort fam)
    {
        List<MibIpForwardRow2> list = new List<MibIpForwardRow2>();
        IntPtr table;
        uint rc = GetIpForwardTable2(fam, out table);
        if (rc != 0) return list;
        try
        {
            int n = Marshal.ReadInt32(table);
            long p0 = table.ToInt64() + 8;
            for (int i = 0; i < n; i++)
            {
                IntPtr p = new IntPtr(p0 + (long)i * ROW_SIZE);
                list.Add((MibIpForwardRow2)Marshal.PtrToStructure(p, typeof(MibIpForwardRow2)));
            }
        }
        finally
        {
            FreeMibTable(table);
        }
        return list;
    }

    static void Fill(ref MibIpForwardRow2 r, ushort fam, byte[] dst, int plen, byte[] hop, int ifIndex)
    {
        r.InterfaceIndex = (uint)ifIndex;
        r.Metric = 0;               // 0 = 交给系统按接口度量算，等价于 netsh 的默认行为
        r.Protocol = PROTO_NETMGMT;
        r.DestinationPrefix.Prefix.Family = fam;
        r.DestinationPrefix.PrefixLength = (byte)plen;
        r.NextHop.Family = fam;

        if (fam == AF_INET)
        {
            r.DestinationPrefix.Prefix.F4 = BitConverter.ToUInt32(dst, 0);
            r.NextHop.F4 = BitConverter.ToUInt32(hop, 0);
            return;
        }

        r.DestinationPrefix.Prefix.A1 = BitConverter.ToUInt32(dst, 0);
        r.DestinationPrefix.Prefix.A2 = BitConverter.ToUInt32(dst, 4);
        r.DestinationPrefix.Prefix.A3 = BitConverter.ToUInt32(dst, 8);
        r.DestinationPrefix.Prefix.A4 = BitConverter.ToUInt32(dst, 12);

        r.NextHop.A1 = BitConverter.ToUInt32(hop, 0);
        r.NextHop.A2 = BitConverter.ToUInt32(hop, 4);
        r.NextHop.A3 = BitConverter.ToUInt32(hop, 8);
        r.NextHop.A4 = BitConverter.ToUInt32(hop, 12);

        // fe80::/10 是 link-local，必须带 scope id（出接口索引），否则内核不认这条下一跳
        bool linkLocal = hop[0] == 0xfe && (hop[1] & 0xc0) == 0x80;
        r.NextHop.A5 = linkLocal ? (uint)ifIndex : 0u;
    }

    // ---------------------------------------------------------------- 对外接口

    /// <summary>
    /// 问内核「去这个地址实际会走哪条路由」，返回 "接口索引|下一跳"，失败返回空串。
    /// 这是 Find-NetRoute 的进程内替代：实测大表下 Find-NetRoute 要 540 ms/次，这里 &lt; 1 ms。
    /// </summary>
    public static string BestRouteFor(string destIp)
    {
        IPAddress ip;
        if (!IPAddress.TryParse(destIp, out ip)) return string.Empty;
        byte[] b = ip.GetAddressBytes();

        SockaddrInet dst = new SockaddrInet();
        dst.Family = (ushort)(b.Length == 4 ? AF_INET : AF_INET6);
        if (b.Length == 4)
        {
            dst.F4 = BitConverter.ToUInt32(b, 0);
        }
        else
        {
            dst.A1 = BitConverter.ToUInt32(b, 0);
            dst.A2 = BitConverter.ToUInt32(b, 4);
            dst.A3 = BitConverter.ToUInt32(b, 8);
            dst.A4 = BitConverter.ToUInt32(b, 12);
        }

        MibIpForwardRow2 best = new MibIpForwardRow2();
        SockaddrInet bestSrc = new SockaddrInet();   // 这个参数不可为 NULL，传 NULL 会得到 87
        uint rc = GetBestRoute2(IntPtr.Zero, 0, IntPtr.Zero, ref dst, 0, ref best, ref bestSrc);
        if (rc != 0) return string.Empty;
        return string.Format("{0}|{1}", best.InterfaceIndex, HopText(best));
    }

    /// <summary>
    /// 同 BestRouteFor，但把「命中的那条路由」的目的前缀也带出来，返回 "接口索引|下一跳|前缀|度量"。
    /// 覆盖对账要用它点名反例：只说「走了 if 41」没用，得说清是被哪条更具体的路由抢走的。
    /// </summary>
    public static string BestRouteDetail(string destIp)
    {
        IPAddress ip;
        if (!IPAddress.TryParse(destIp, out ip)) return string.Empty;
        byte[] b = ip.GetAddressBytes();

        SockaddrInet dst = new SockaddrInet();
        dst.Family = (ushort)(b.Length == 4 ? AF_INET : AF_INET6);
        if (b.Length == 4)
        {
            dst.F4 = BitConverter.ToUInt32(b, 0);
        }
        else
        {
            dst.A1 = BitConverter.ToUInt32(b, 0);
            dst.A2 = BitConverter.ToUInt32(b, 4);
            dst.A3 = BitConverter.ToUInt32(b, 8);
            dst.A4 = BitConverter.ToUInt32(b, 12);
        }

        MibIpForwardRow2 best = new MibIpForwardRow2();
        SockaddrInet bestSrc = new SockaddrInet();
        uint rc = GetBestRoute2(IntPtr.Zero, 0, IntPtr.Zero, ref dst, 0, ref best, ref bestSrc);
        if (rc != 0) return string.Empty;
        return string.Format("{0}|{1}|{2}|{3}", best.InterfaceIndex, HopText(best), DstText(best), best.Metric);
    }

    /// <summary>诊断用：把 GetBestRoute2 的返回码也带出来。</summary>
    public static string BestRouteDiag(string destIp)
    {
        IPAddress ip;
        if (!IPAddress.TryParse(destIp, out ip)) return "地址解析失败";
        byte[] b = ip.GetAddressBytes();

        SockaddrInet dst = new SockaddrInet();
        dst.Family = (ushort)(b.Length == 4 ? AF_INET : AF_INET6);
        if (b.Length == 4) { dst.F4 = BitConverter.ToUInt32(b, 0); }
        else
        {
            dst.A1 = BitConverter.ToUInt32(b, 0);
            dst.A2 = BitConverter.ToUInt32(b, 4);
            dst.A3 = BitConverter.ToUInt32(b, 8);
            dst.A4 = BitConverter.ToUInt32(b, 12);
        }

        MibIpForwardRow2 best = new MibIpForwardRow2();
        SockaddrInet bestSrc = new SockaddrInet();
        uint rc = GetBestRoute2(IntPtr.Zero, 0, IntPtr.Zero, ref dst, 0, ref best, ref bestSrc);
        return string.Format("rc={0}({1}) size={2} ", rc, ErrorText(rc), Marshal.SizeOf(typeof(MibIpForwardRow2)))
             + string.Format("if={0} hop={1}", best.InterfaceIndex, HopText(best));
    }

    /// <summary>整表快照，每行 "前缀|接口索引|下一跳|度量"。</summary>
    public static string[] Dump(string family)
    {
        List<MibIpForwardRow2> rows = Snapshot(Fam(family));
        string[] o = new string[rows.Count];
        for (int i = 0; i < rows.Count; i++)
        {
            o[i] = string.Format("{0}|{1}|{2}|{3}",
                DstText(rows[i]), rows[i].InterfaceIndex, HopText(rows[i]), rows[i].Metric);
        }
        return o;
    }

    /// <summary>返回 cidrs 里"还没有指向 ifIndex/nextHop"的那些（幂等补差量用）。</summary>
    public static string[] Missing(string[] cidrs, string family, int ifIndex, string nextHop)
    {
        HashSet<string> have = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (MibIpForwardRow2 r in Snapshot(Fam(family)))
        {
            if ((int)r.InterfaceIndex != ifIndex) continue;
            if (!HopEquals(r, nextHop)) continue;
            have.Add(DstText(r));
        }
        List<string> miss = new List<string>(cidrs.Length);
        foreach (string c in cidrs)
        {
            if (!have.Contains(Normalize(c))) miss.Add(c);
        }
        return miss.ToArray();
    }

    /// <summary>统计 cidrs 里已经正确指向 ifIndex/nextHop 的条数。</summary>
    public static int CountMatching(string[] cidrs, string family, int ifIndex, string nextHop)
    {
        return cidrs.Length - Missing(cidrs, family, ifIndex, nextHop).Length;
    }

    /// <summary>批量写入，返回人类可读摘要。已存在（5010）单列出来，是否真的生效以 Dump 复核为准。</summary>
    public static string AddMany(string[] cidrs, int ifIndex, string nextHop)
    {
        IPAddress hopIp;
        if (!IPAddress.TryParse(nextHop, out hopIp))
        {
            return "网关地址无法解析：" + nextHop;
        }
        byte[] hop = hopIp.GetAddressBytes();
        ushort fam = (ushort)(hop.Length == 4 ? AF_INET : AF_INET6);

        int ok = 0, dup = 0;
        Dictionary<uint, int> fails = new Dictionary<uint, int>();
        MibIpForwardRow2 row = new MibIpForwardRow2();

        foreach (string c in cidrs)
        {
            byte[] dst;
            int plen;
            if (!ParsePrefix(c, out dst, out plen) || dst.Length != hop.Length)
            {
                Bump(fails, ERR_BAD_PREFIX);
                continue;
            }
            row = new MibIpForwardRow2();
            InitializeIpForwardEntry(ref row);
            Fill(ref row, fam, dst, plen, hop, ifIndex);
            uint rc = CreateIpForwardEntry2(ref row);
            if (rc == 0) ok++;
            else if (rc == ERR_ALREADY_EXISTS) dup++;
            else Bump(fails, rc);
        }

        StringBuilder sb = new StringBuilder();
        sb.AppendFormat("成功 {0} 条", ok);
        if (dup > 0) sb.AppendFormat("，已存在 {0} 条", dup);
        int bad = cidrs.Length - ok - dup;
        if (bad > 0) sb.AppendFormat("，失败 {0} 条", bad);
        foreach (KeyValuePair<uint, int> kv in fails)
        {
            sb.AppendFormat("（{0} × {1}）", ErrorText(kv.Key), kv.Value);
        }
        return sb.ToString();
    }

    /// <summary>
    /// 批量删除：拿表里的原始行去删，只删「前缀在 cidrs 里 && 接口匹配 && 下一跳匹配」的条目。
    /// nextHop 传空字符串表示不校验下一跳（state.json 丢失时用）。返回实际删除条数。
    /// </summary>
    public static int DeleteMany(string[] cidrs, string family, int ifIndex, string nextHop, out string summary)
    {
        HashSet<string> want = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (string c in cidrs) want.Add(Normalize(c));

        int ok = 0, gone = 0;
        Dictionary<uint, int> fails = new Dictionary<uint, int>();

        foreach (MibIpForwardRow2 r in Snapshot(Fam(family)))
        {
            if (!want.Contains(DstText(r))) continue;
            if (ifIndex > 0 && (int)r.InterfaceIndex != ifIndex) continue;
            if (!HopEquals(r, nextHop)) continue;

            MibIpForwardRow2 row = r;
            uint rc = DeleteIpForwardEntry2(ref row);
            if (rc == 0) ok++;
            else if (rc == ERR_NOT_FOUND) gone++;
            else Bump(fails, rc);
        }

        StringBuilder sb = new StringBuilder();
        sb.AppendFormat("已删除 {0} 条", ok);
        if (gone > 0) sb.AppendFormat("，{0} 条在删除时已不存在", gone);
        foreach (KeyValuePair<uint, int> kv in fails)
        {
            sb.AppendFormat("，失败 {0}（{1}）", kv.Value, ErrorText(kv.Key));
        }
        summary = sb.ToString();
        return ok;
    }
}
