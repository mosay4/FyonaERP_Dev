# plug.ps1 <lab folder> <file for the devices' names>: the virtual scanners,
# as devices of this (test) machine. Administrator.
param($Lab, $EnvFile)
$inf = Get-Item $Lab\package\vscan.inf
foreach ($s in 'Root','TrustedPublisher') { Import-Certificate $Lab\package\lab.cer -CertStoreLocation "Cert:\LocalMachine\$s" | Out-Null }
pnputil /add-driver $inf.FullName
Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices; using System.Text;
public static class Dev {
  [StructLayout(LayoutKind.Sequential)] struct Info { public int Size; public Guid Class; public int Inst; public IntPtr R; }
  [DllImport("setupapi.dll", SetLastError=true)] static extern IntPtr SetupDiCreateDeviceInfoList(ref Guid c, IntPtr w);
  [DllImport("setupapi.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool SetupDiCreateDeviceInfoW(IntPtr s, string n, ref Guid c, string d, IntPtr w, int f, ref Info i);
  [DllImport("setupapi.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool SetupDiSetDeviceRegistryPropertyW(IntPtr s, ref Info i, int p, byte[] b, int n);
  [DllImport("setupapi.dll", SetLastError=true)] static extern bool SetupDiCallClassInstaller(int f, IntPtr s, ref Info i);
  [DllImport("newdev.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool UpdateDriverForPlugAndPlayDevicesW(IntPtr w, string id, string inf, int f, out bool reboot);
  static void Ok(bool b) { if (!b) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error()); }
  public static void Add(string id, string inf) {
    var c = new Guid("745a17a0-74d3-11d0-b6fe-00a0c90f57da");
    var s = SetupDiCreateDeviceInfoList(ref c, IntPtr.Zero);
    var i = new Info(); i.Size = Marshal.SizeOf(i);
    Ok(SetupDiCreateDeviceInfoW(s, "HIDClass", ref c, null, IntPtr.Zero, 1, ref i));
    var b = Encoding.Unicode.GetBytes(id + "\0\0");
    Ok(SetupDiSetDeviceRegistryPropertyW(s, ref i, 1, b, b.Length));
    Ok(SetupDiCallClassInstaller(0x19, s, ref i));
    bool r; Ok(UpdateDriverForPlugAndPlayDevicesW(IntPtr.Zero, id, inf, 1, out r));
  }
}
'@
foreach ($id in 'root\FyonaLabPos','root\FyonaLabKeys','root\FyonaLabHand','root\FyonaLabBoth','root\FyonaLabSecond') { [Dev]::Add($id, $inf.FullName); "added $id" }
Push-Location $Lab\com
.\setupc.exe --silent install PortName=COM20,PlugInMode=yes -
.\setupc.exe --silent list
Pop-Location
Start-Sleep 8
Get-PnpDevice -PresentOnly | Where-Object { $_.FriendlyName -match 'FYONA|com0com|HID|Barcode|Scanner' -or $_.Class -match 'Keyboard|Ports|Barcode|CNC|POS' } | Format-Table Status, Class, FriendlyName, InstanceId -AutoSize | Out-String -Width 220
function Id($name) { (Get-PnpDevice -PresentOnly | Where-Object FriendlyName -match $name | Select-Object -First 1).InstanceId }
"FYONA_LAB_POS=$(Id 'FYONA Lab HID POS')" | Tee-Object -Append $EnvFile
"FYONA_LAB_KEYS=$(Id 'FYONA Lab keyboard scanner')" | Tee-Object -Append $EnvFile
"FYONA_LAB_COM=$(Id '\(COM20\)')" | Tee-Object -Append $EnvFile
