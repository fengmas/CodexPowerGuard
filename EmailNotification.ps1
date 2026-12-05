function Set-MachineSecretFileAcl {
    param(
        [Parameter(Mandatory)]
        [string]$FilePath
    )

    $acl = Get-Acl -LiteralPath $FilePath
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($identity in @('NT AUTHORITY\SYSTEM', 'BUILTIN\Administrators')) {
        $rule = [Security.AccessControl.FileSystemAccessRule]::new(
            $identity,
            'FullControl',
            'Allow'
        )
        [void]$acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $FilePath -AclObject $acl
}

function Get-MachineDpapiFilePath {
    param(
        [string]$FilePath = 'C:\ProgramData\CodexAutoShutdown\email-secret.dat'
    )
    return $FilePath
}

function Save-MachineEmailPassword {
    param(
        [Parameter(Mandatory)]
        [string]$Password,
        [string]$FilePath = 'C:\ProgramData\CodexAutoShutdown\email-secret.dat'
    )

    Add-Type -AssemblyName System.Security
    $bytes = [Text.Encoding]::UTF8.GetBytes($Password)
    try {
        $protected = [Security.Cryptography.ProtectedData]::Protect(
            $bytes,
            $null,
            [Security.Cryptography.DataProtectionScope]::LocalMachine
        )
        [IO.File]::WriteAllBytes($FilePath, $protected)
    }
    finally {
        [Array]::Clear($bytes, 0, $bytes.Length)
    }
}

function Get-MachineEmailPassword {
    param(
        [string]$FilePath = 'C:\ProgramData\CodexAutoShutdown\email-secret.dat'
    )

    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
        return $null
    }

    Add-Type -AssemblyName System.Security
    $protected = [IO.File]::ReadAllBytes($FilePath)
    $bytes = [Security.Cryptography.ProtectedData]::Unprotect(
        $protected,
        $null,
        [Security.Cryptography.DataProtectionScope]::LocalMachine
    )
    try {
        return [Text.Encoding]::UTF8.GetString($bytes)
    }
    finally {
        [Array]::Clear($bytes, 0, $bytes.Length)
    }
}

function Initialize-MachineEmailPassword {
    param(
        [string]$FilePath = 'C:\ProgramData\CodexAutoShutdown\email-secret.dat'
    )

    $config = Get-EmailConfiguration
    if (-not $config) {
        return $false
    }

    $password = Get-StoredEmailPassword -CredentialTarget $config.CredentialTarget
    if (-not $password) {
        return $false
    }

    Save-MachineEmailPassword -Password $password -FilePath $FilePath
    Set-MachineSecretFileAcl -FilePath $FilePath
    return $true
}

function Get-StoredEmailPassword {
    param(
        [Parameter(Mandatory)]
        [string]$CredentialTarget
    )

    if (-not ('CodexAutoShutdown.CredentialStore' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace CodexAutoShutdown
{
    public static class CredentialStore
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct CREDENTIAL
        {
            public uint Flags;
            public uint Type;
            public string TargetName;
            public string Comment;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
            public uint CredentialBlobSize;
            public IntPtr CredentialBlob;
            public uint Persist;
            public uint AttributeCount;
            public IntPtr Attributes;
            public string TargetAlias;
            public string UserName;
        }

        [DllImport("advapi32.dll", EntryPoint = "CredReadW", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool CredRead(string target, uint type, uint flags, out IntPtr credential);

        [DllImport("advapi32.dll", EntryPoint = "CredWriteW", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool CredWrite(ref CREDENTIAL credential, uint flags);

        [DllImport("advapi32.dll", EntryPoint = "CredFree", SetLastError = true)]
        private static extern void CredFree(IntPtr credential);

        public static string ReadPassword(string target, string expectedUser)
        {
            IntPtr pointer;
            if (!CredRead(target, 1, 0, out pointer))
            {
                int error = Marshal.GetLastWin32Error();
                if (error == 1168) return null;
                throw new Win32Exception(error);
            }

            try
            {
                CREDENTIAL credential = (CREDENTIAL)Marshal.PtrToStructure(pointer, typeof(CREDENTIAL));
                if (!String.Equals(credential.UserName ?? "", expectedUser ?? "", StringComparison.OrdinalIgnoreCase))
                {
                    throw new InvalidOperationException("Stored credential user does not match the configured SMTP user.");
                }
                return Marshal.PtrToStringUni(credential.CredentialBlob, (int)credential.CredentialBlobSize / 2);
            }
            finally
            {
                CredFree(pointer);
            }
        }

        public static void WritePassword(string target, string user, string password)
        {
            IntPtr blob = Marshal.StringToCoTaskMemUni(password);
            try
            {
                CREDENTIAL credential = new CREDENTIAL();
                credential.Type = 1;
                credential.TargetName = target;
                credential.UserName = user;
                credential.CredentialBlob = blob;
                credential.CredentialBlobSize = (uint)System.Text.Encoding.Unicode.GetByteCount(password);
                credential.Persist = 2;
                if (!CredWrite(ref credential, 0))
                {
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                }
            }
            finally
            {
                Marshal.ZeroFreeCoTaskMemUnicode(blob);
            }
        }
    }
}
'@
    }

    $config = Get-EmailConfiguration
    $password = [CodexAutoShutdown.CredentialStore]::ReadPassword($CredentialTarget, [string]$config.SmtpUser)
    if ($password) {
        return $password
    }

    return Get-MachineEmailPassword
}

function Get-EmailConfiguration {
    param(
        [string]$ConfigPath = 'C:\ProgramData\CodexAutoShutdown\config.json'
    )

    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        return $null
    }

    $config = (Get-Content -LiteralPath $ConfigPath -Raw) | ConvertFrom-Json
    $required = @('SmtpServer', 'SmtpPort', 'From', 'To', 'CredentialTarget')
    $missing = @($required | Where-Object { -not $config.$_ })
    if ($missing.Count -gt 0) {
        throw "Email configuration at $ConfigPath is missing: $($missing -join ', ')"
    }

    $config | Add-Member -NotePropertyName ConfigPath -NotePropertyValue $ConfigPath -Force
    return $config
}

function Send-SmtpMessage {
    param(
        [Parameter(Mandatory)]
        [string]$SmtpServer,
        [Parameter(Mandatory)]
        [int]$SmtpPort,
        [string]$SmtpUser,
        [string]$Password,
        [Parameter(Mandatory)]
        [string]$From,
        [Parameter(Mandatory)]
        [string[]]$To,
        [Parameter(Mandatory)]
        [string]$Subject,
        [Parameter(Mandatory)]
        [string]$Body,
        [bool]$EnableSsl = $true
    )

        $certificateErrors = [System.Net.Security.RemoteCertificateValidationCallback] {
            param($sender, $certificate, $chain, $errors)
            return ($errors -eq [System.Net.Security.SslPolicyErrors]::None)
        }
        $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $connectTask = $client.ConnectAsync($SmtpServer, $SmtpPort)
        if (-not $connectTask.Wait(8000)) {
            throw "SMTP connection to $SmtpServer`:$SmtpPort timed out."
        }
        $client.ReceiveTimeout = 10000
        $client.SendTimeout = 10000
        $stream = $client.GetStream()

        if ($SmtpPort -eq 465) {
            $ssl = [System.Net.Security.SslStream]::new($stream, $false, $certificateErrors)
            try {
                $ssl.AuthenticateAsClient($SmtpServer)
                $stream = $ssl
            }
            catch {
                $ssl.Dispose()
                throw
            }
        }

        $writer = [System.IO.StreamWriter]::new($stream, [System.Text.Encoding]::ASCII, 1024, $true)
        $writer.NewLine = "`r`n"
        $writer.AutoFlush = $true

        function Read-SmtpResponse {
            param([System.IO.StreamReader]$Reader)

            $lines = [System.Collections.Generic.List[string]]::new()
            while ($true) {
                $line = $Reader.ReadLine()
                if ($null -eq $line) {
                    throw 'SMTP server closed the connection unexpectedly.'
                }
                $lines.Add($line)
                if ($line.Length -ge 4 -and $line[3] -eq ' ') {
                    break
                }
            }
            return [pscustomobject]@{
                Text = ($lines -join "`r`n")
                Code = [int]$lines[$lines.Count - 1].Substring(0, 3)
            }
        }

        function Send-SmtpCommand {
            param(
                [System.IO.StreamWriter]$Writer,
                [System.IO.StreamReader]$Reader,
                [string]$Command,
                [int[]]$Expected
            )

            if ($Command) {
                $Writer.WriteLine($Command)
            }
            $response = Read-SmtpResponse -Reader $Reader
            if ($response.Code -notin $Expected) {
                throw "SMTP command failed: $($response.Text)"
            }
            return $response
        }

        $reader = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::ASCII, $false, 1024, $true)
        try {
            $greeting = Read-SmtpResponse -Reader $reader
            if ($greeting.Code -ne 220) {
                throw "SMTP greeting failed: $($greeting.Text)"
            }

            $hostName = [System.Net.Dns]::GetHostName()
            $ehloResponse = Send-SmtpCommand -Writer $writer -Reader $reader -Command "EHLO $hostName" -Expected @(250)
            $serverFeatures = $ehloResponse.Text
            if ($EnableSsl -and $SmtpPort -ne 465) {
                if ($serverFeatures -notmatch '(?im)^250[- ]STARTTLS\b') {
                    $writer.WriteLine('QUIT')
                    [void](Read-SmtpResponse -Reader $reader)
                    $client.Close()
                    $client = [System.Net.Sockets.TcpClient]::new()
                    $connectTask = $client.ConnectAsync($SmtpServer, 465)
                    if (-not $connectTask.Wait(8000)) {
                        throw "SMTP connection to $SmtpServer`:465 timed out."
                    }
                    $client.ReceiveTimeout = 10000
                    $client.SendTimeout = 10000
                    $stream = [System.Net.Security.SslStream]::new($client.GetStream(), $false, $certificateErrors)
                    try {
                        $stream.AuthenticateAsClient($SmtpServer)
                    }
                    catch {
                        $stream.Dispose()
                        throw
                    }
                    $writer.Dispose()
                    $reader.Dispose()
                    $writer = [System.IO.StreamWriter]::new($stream, [System.Text.Encoding]::ASCII, 1024, $true)
                    $writer.NewLine = "`r`n"
                    $writer.AutoFlush = $true
                    $reader = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::ASCII, $false, 1024, $true)
                    $implicitGreeting = Read-SmtpResponse -Reader $reader
                    if ($implicitGreeting.Code -ne 220) {
                        throw "SMTP greeting failed after implicit TLS: $($implicitGreeting.Text)"
                    }
                    [void](Send-SmtpCommand -Writer $writer -Reader $reader -Command "EHLO $hostName" -Expected @(250))
                }
                else {
                    [void](Send-SmtpCommand -Writer $writer -Reader $reader -Command 'STARTTLS' -Expected @(220))
                    $ssl = [System.Net.Security.SslStream]::new($stream, $false, $certificateErrors)
                    try {
                        $ssl.AuthenticateAsClient($SmtpServer)
                        $stream = $ssl
                    }
                    catch {
                        $ssl.Dispose()
                        throw
                    }
                    $writer.Dispose()
                    $reader.Dispose()
                    $writer = [System.IO.StreamWriter]::new($stream, [System.Text.Encoding]::ASCII, 1024, $true)
                    $writer.NewLine = "`r`n"
                    $writer.AutoFlush = $true
                    $reader = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::ASCII, $false, 1024, $true)
                    [void](Send-SmtpCommand -Writer $writer -Reader $reader -Command "EHLO $hostName" -Expected @(250))
                }
            }

            if ($SmtpUser -and $Password) {
                $auth = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes("`0$SmtpUser`0$Password"))
                [void](Send-SmtpCommand -Writer $writer -Reader $reader -Command "AUTH PLAIN $auth" -Expected @(235))
            }
            [void](Send-SmtpCommand -Writer $writer -Reader $reader -Command "MAIL FROM:<$From>" -Expected @(250))
            foreach ($recipient in $To) {
                [void](Send-SmtpCommand -Writer $writer -Reader $reader -Command "RCPT TO:<$recipient>" -Expected @(250, 251))
            }
            [void](Send-SmtpCommand -Writer $writer -Reader $reader -Command 'DATA' -Expected @(354))

            $encodedSubject = '=?UTF-8?B?' + [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Subject)) + '?='
            $messageId = '<{0}@{1}>' -f [guid]::NewGuid().ToString('N'), $hostName
            $messageText = @(
                "From: $From"
                "To: $($To -join ', ')"
                "Subject: $encodedSubject"
                "Date: $((Get-Date).ToUniversalTime().ToString('r'))"
                "Message-ID: $messageId"
                'MIME-Version: 1.0'
                'Content-Type: text/plain; charset=utf-8'
                'Content-Transfer-Encoding: base64'
                ''
                [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Body), [System.Base64FormattingOptions]::InsertLineBreaks)
            ) -join "`r`n"
            $writer.WriteLine($messageText)
            $writer.WriteLine('.')
            $dataResponse = Read-SmtpResponse -Reader $reader
            if ($dataResponse.Code -ne 250) {
                throw "SMTP DATA failed: $($dataResponse.Text)"
            }
            [void](Send-SmtpCommand -Writer $writer -Reader $reader -Command 'QUIT' -Expected @(221))
            return $messageId
        }
        finally {
            $reader.Dispose()
            $writer.Dispose()
            $stream.Dispose()
        }
    }
    finally {
        $client.Dispose()
    }
}

function Send-ShutdownNotification {
    param(
        [Parameter(Mandatory)]
        [string]$Subject,
        [Parameter(Mandatory)]
        [string]$Body,
        [string]$ConfigPath = 'C:\ProgramData\CodexAutoShutdown\config.json'
    )

    $config = Get-EmailConfiguration -ConfigPath $ConfigPath
    if (-not $config) {
        throw "Email is not configured. Missing config file: $ConfigPath"
    }

    $securePassword = Get-StoredEmailPassword -CredentialTarget $config.CredentialTarget
    if (-not $securePassword) {
        throw "Stored SMTP password was not found for credential target '$($config.CredentialTarget)'."
    }

    Send-SmtpMessage `
        -SmtpServer ([string]$config.SmtpServer) `
        -SmtpPort ([int]$config.SmtpPort) `
        -SmtpUser ([string]$config.SmtpUser) `
        -Password $securePassword `
        -From ([string]$config.From) `
        -To @($config.To | ForEach-Object { [string]$_ }) `
        -Subject $Subject `
        -Body $Body `
        -EnableSsl ([bool]$config.EnableSsl)
}
