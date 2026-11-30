$sig = @'
[DllImport("advapi32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
public static extern bool CredRead(string target, int type, int flags, out IntPtr credential);
[StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
public struct CREDENTIAL {
    public int Flags; public int Type; public string TargetName; public string Comment;
    public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
    public int CredentialBlobSize; public IntPtr CredentialBlob; public int Persist;
    public int AttributeCount; public IntPtr Attributes; public string TargetAlias; public string UserName;
}
[DllImport("advapi32.dll")]
public static extern void CredFree(IntPtr cred);
'@
Add-Type -MemberDefinition $sig -Name WC -Namespace N
$ptr = [IntPtr]::Zero
$target = 'LegacyGeneric:target=git:https://github.com'
if ([N.WC]::CredRead($target, 1, 0, [ref]$ptr)) {
    $c = [System.Runtime.InteropServices.Marshal]::PtrToStructure($ptr, [Type]'N.WC+CREDENTIAL')
    $bytes = New-Object byte[] $c.CredentialBlobSize
    [System.Runtime.InteropServices.Marshal]::Copy($c.CredentialBlob, $bytes, 0, $c.CredentialBlobSize)
    [System.Text.Encoding]::Unicode.GetString($bytes)
    [N.WC]::CredFree($ptr)
} else { "FAILED: " + [System.Runtime.InteropServices.Marshal]::GetLastWin32Error() }
