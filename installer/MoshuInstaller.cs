using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Win32;

[assembly: AssemblyTitle("墨枢作家助手 安装程序")]
[assembly: AssemblyProduct("墨枢作家助手")]
[assembly: AssemblyVersion("4.1.0.0")]

namespace MoshuInstaller
{
    internal static class Program
    {
        [DllImport("shell32.dll")]
        private static extern void SHChangeNotify(int wEventId, uint uFlags, IntPtr dwItem1, IntPtr dwItem2);

        internal static void RefreshShellIcons()
        {
            try { SHChangeNotify(0x08000000, 0x0000, IntPtr.Zero, IntPtr.Zero); } catch { }
        }

        [STAThread]
        private static void Main()
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new InstallerForm());
        }
    }

    internal sealed class InstallerForm : Form
    {
        private const string AppName = "墨枢作家助手";
        private const string ExeName = "墨枢作家助手.exe";
        private const string RegKey = @"Software\Microsoft\Windows\CurrentVersion\Uninstall\MoshuWriterAssistant";

        private readonly TextBox _dirBox;
        private readonly Button _browseBtn;
        private readonly CheckBox _desktopChk;
        private readonly CheckBox _startMenuChk;
        private readonly CheckBox _launchChk;
        private readonly ProgressBar _progressBar;
        private readonly Label _statusLabel;
        private readonly Button _installBtn;
        private readonly Button _closeBtn;
        private bool _installed;
        private string _installedExe = "";

        public InstallerForm()
        {
            Text = AppName + " - 安装向导";
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;
            ClientSize = new Size(520, 340);
            BackColor = Color.FromArgb(249, 249, 248);
            Font = new Font("Microsoft YaHei UI", 9.5f);

            try
            {
                Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
            }
            catch { }

            var headerPanel = new Panel
            {
                Dock = DockStyle.Top,
                Height = 76,
                BackColor = Color.FromArgb(20, 20, 19),
                Padding = new Padding(20, 14, 20, 10)
            };
            var titleLbl = new Label
            {
                Text = AppName,
                ForeColor = Color.FromArgb(249, 249, 248),
                Font = new Font("Microsoft YaHei UI", 14f, FontStyle.Bold),
                AutoSize = true,
                Location = new Point(20, 14)
            };
            var subLbl = new Label
            {
                Text = "长篇网文创作 · 榜单拆书 · 读者口碑复盘桌面端（无需管理员权限，覆盖安装自动保留数据）",
                ForeColor = Color.FromArgb(180, 180, 176),
                Font = new Font("Microsoft YaHei UI", 8.5f),
                AutoSize = true,
                Location = new Point(21, 44)
            };
            headerPanel.Controls.Add(titleLbl);
            headerPanel.Controls.Add(subLbl);
            Controls.Add(headerPanel);

            var dirLbl = new Label
            {
                Text = "安装目录：",
                AutoSize = true,
                Location = new Point(22, 94),
                ForeColor = Color.FromArgb(30, 30, 28)
            };
            Controls.Add(dirLbl);

            string defaultDir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Programs",
                AppName
            );
            _dirBox = new TextBox
            {
                Text = defaultDir,
                Location = new Point(22, 118),
                Width = 392,
                Font = new Font("Microsoft YaHei UI", 9.5f)
            };
            Controls.Add(_dirBox);

            _browseBtn = new Button
            {
                Text = "浏览...",
                Location = new Point(422, 116),
                Size = new Size(76, 27),
                FlatStyle = FlatStyle.System
            };
            _browseBtn.Click += delegate
            {
                using (var dlg = new FolderBrowserDialog())
                {
                    dlg.Description = "选择 " + AppName + " 的安装位置";
                    dlg.SelectedPath = Directory.Exists(_dirBox.Text) ? _dirBox.Text : Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
                    if (dlg.ShowDialog(this) == DialogResult.OK && !string.IsNullOrWhiteSpace(dlg.SelectedPath))
                    {
                        string chosen = dlg.SelectedPath.TrimEnd('\\');
                        if (!chosen.EndsWith(AppName, StringComparison.OrdinalIgnoreCase))
                        {
                            chosen = Path.Combine(chosen, AppName);
                        }
                        _dirBox.Text = chosen;
                    }
                }
            };
            Controls.Add(_browseBtn);

            _desktopChk = new CheckBox
            {
                Text = "创建桌面快捷方式",
                Checked = true,
                AutoSize = true,
                Location = new Point(22, 158)
            };
            _startMenuChk = new CheckBox
            {
                Text = "创建「开始菜单」快捷方式与卸载入口",
                Checked = true,
                AutoSize = true,
                Location = new Point(190, 158)
            };
            _launchChk = new CheckBox
            {
                Text = "安装完成后立即启动 " + AppName,
                Checked = true,
                AutoSize = true,
                Location = new Point(22, 186)
            };
            Controls.Add(_desktopChk);
            Controls.Add(_startMenuChk);
            Controls.Add(_launchChk);

            _progressBar = new ProgressBar
            {
                Location = new Point(22, 226),
                Size = new Size(476, 18),
                Minimum = 0,
                Maximum = 100,
                Value = 0
            };
            Controls.Add(_progressBar);

            _statusLabel = new Label
            {
                Text = "准备就绪，点击「立即安装」开始部署。",
                Location = new Point(22, 250),
                Size = new Size(476, 22),
                ForeColor = Color.FromArgb(95, 95, 90),
                Font = new Font("Microsoft YaHei UI", 8.8f)
            };
            Controls.Add(_statusLabel);

            _installBtn = new Button
            {
                Text = "立即安装",
                Location = new Point(312, 286),
                Size = new Size(96, 32),
                BackColor = Color.FromArgb(20, 20, 19),
                ForeColor = Color.White,
                FlatStyle = FlatStyle.Flat
            };
            _installBtn.FlatAppearance.BorderSize = 0;
            _installBtn.Click += async delegate { await RunInstallAsync(); };
            Controls.Add(_installBtn);

            _closeBtn = new Button
            {
                Text = "取消",
                Location = new Point(416, 286),
                Size = new Size(82, 32),
                FlatStyle = FlatStyle.System
            };
            _closeBtn.Click += delegate { Close(); };
            Controls.Add(_closeBtn);
        }

        private void SetProgress(int pct, string msg)
        {
            if (InvokeRequired)
            {
                BeginInvoke(new Action<int, string>(SetProgress), pct, msg);
                return;
            }
            _progressBar.Value = Math.Max(0, Math.Min(100, pct));
            _statusLabel.Text = msg;
        }

        private static void StopRunningInstances()
        {
            string[] names = new[] { "墨枢作家助手" };
            foreach (string name in names)
            {
                try
                {
                    foreach (var p in Process.GetProcessesByName(name))
                    {
                        try { p.Kill(); p.WaitForExit(2000); } catch { }
                    }
                }
                catch { }
            }
        }

        private static void CreateShortcut(string shortcutPath, string targetPath, string workingDir, string iconPath, string description)
        {
            string dir = Path.GetDirectoryName(shortcutPath);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            Type shellType = Type.GetTypeFromProgID("WScript.Shell");
            if (shellType == null) return;
            object shell = Activator.CreateInstance(shellType);
            try
            {
                object sc = shellType.InvokeMember("CreateShortcut", BindingFlags.InvokeMethod, null, shell, new object[] { shortcutPath });
                Type scType = sc.GetType();
                scType.InvokeMember("TargetPath", BindingFlags.SetProperty, null, sc, new object[] { targetPath });
                scType.InvokeMember("WorkingDirectory", BindingFlags.SetProperty, null, sc, new object[] { workingDir });
                scType.InvokeMember("Description", BindingFlags.SetProperty, null, sc, new object[] { description });
                if (File.Exists(iconPath))
                {
                    scType.InvokeMember("IconLocation", BindingFlags.SetProperty, null, sc, new object[] { iconPath + ",0" });
                }
                else
                {
                    scType.InvokeMember("IconLocation", BindingFlags.SetProperty, null, sc, new object[] { targetPath + ",0" });
                }
                scType.InvokeMember("Save", BindingFlags.InvokeMethod, null, sc, null);
                Marshal.FinalReleaseComObject(sc);
            }
            finally
            {
                Marshal.FinalReleaseComObject(shell);
            }
        }

        private static void WriteUninstallerAndRegistry(string installDir, string exePath, string iconPath)
        {
            string desktopLnk = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory), AppName + ".lnk");
            string startDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Programs), AppName);
            string uninstBat = Path.Combine(installDir, "卸载_墨枢作家助手.bat");

            var sb = new StringBuilder();
            sb.AppendLine("@echo off");
            sb.AppendLine("chcp 65001 >nul");
            sb.AppendLine("echo 正在卸载 墨枢作家助手...");
            sb.AppendLine("taskkill /F /IM \"" + ExeName + "\" >nul 2>&1");
            sb.AppendLine("del /F /Q \"" + desktopLnk + "\" >nul 2>&1");
            sb.AppendLine("rmdir /S /Q \"" + startDir + "\" >nul 2>&1");
            sb.AppendLine("reg delete \"HKCU\\" + RegKey + "\" /f >nul 2>&1");
            sb.AppendLine("echo 已移除快捷方式与注册信息。您的写作数据库保存在 data 目录中，如需彻底清空请手动删除安装目录。");
            sb.AppendLine("cd /d \"%TEMP%\"");
            sb.AppendLine("start \"\" /b cmd /c \"ping 127.0.0.1 -n 2 >nul & rmdir /S /Q \\\"" + Path.Combine(installDir, "_internal") + "\\\" & del /F /Q \\\"" + exePath + "\\\"\"");
            sb.AppendLine("pause");
            File.WriteAllText(uninstBat, sb.ToString(), new UTF8Encoding(false));

            try
            {
                using (RegistryKey key = Registry.CurrentUser.CreateSubKey(RegKey))
                {
                    if (key != null)
                    {
                        key.SetValue("DisplayName", AppName);
                        key.SetValue("DisplayVersion", "4.1.0");
                        key.SetValue("Publisher", "墨枢写作实验室");
                        key.SetValue("InstallLocation", installDir);
                        key.SetValue("DisplayIcon", File.Exists(iconPath) ? iconPath : exePath);
                        key.SetValue("UninstallString", "cmd.exe /c \"" + uninstBat + "\"");
                        key.SetValue("NoModify", 1, RegistryValueKind.DWord);
                        key.SetValue("NoRepair", 1, RegistryValueKind.DWord);
                    }
                }
            }
            catch { }
        }

        private async Task RunInstallAsync()
        {
            if (_installed)
            {
                if (_launchChk.Checked && File.Exists(_installedExe))
                {
                    Process.Start(new ProcessStartInfo
                    {
                        FileName = _installedExe,
                        WorkingDirectory = Path.GetDirectoryName(_installedExe),
                        UseShellExecute = true
                    });
                }
                Close();
                return;
            }

            string targetDir = (_dirBox.Text ?? "").Trim();
            if (string.IsNullOrEmpty(targetDir))
            {
                MessageBox.Show(this, "请选择有效的安装目录。", AppName, MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }

            _installBtn.Enabled = false;
            _browseBtn.Enabled = false;
            _dirBox.Enabled = false;
            _desktopChk.Enabled = false;
            _startMenuChk.Enabled = false;

            bool wantDesktop = _desktopChk.Checked;
            bool wantStartMenu = _startMenuChk.Checked;

            try
            {
                await Task.Run(delegate
                {
                    SetProgress(5, "正在关闭运行中的旧版进程...");
                    StopRunningInstances();
                    Directory.CreateDirectory(targetDir);

                    SetProgress(12, "正在读取安装包内容...");
                    Assembly asm = Assembly.GetExecutingAssembly();
                    using (Stream payload = asm.GetManifestResourceStream("payload.zip"))
                    {
                        if (payload == null)
                        {
                            throw new InvalidOperationException("安装包内缺少程序载荷 payload.zip，请重新构建安装包。");
                        }
                        using (var archive = new ZipArchive(payload, ZipArchiveMode.Read))
                        {
                            int total = Math.Max(1, archive.Entries.Count);
                            int done = 0;
                            foreach (ZipArchiveEntry entry in archive.Entries)
                            {
                                string rel = entry.FullName.Replace('/', '\\').TrimStart('\\');
                                if (string.IsNullOrEmpty(rel)) { done++; continue; }

                                // Preserve user's existing SQLite database on upgrade
                                if (rel.StartsWith("data\\", StringComparison.OrdinalIgnoreCase) &&
                                    File.Exists(Path.Combine(targetDir, rel)))
                                {
                                    done++;
                                    continue;
                                }

                                string destPath = Path.Combine(targetDir, rel);
                                if (entry.FullName.EndsWith("/") || entry.FullName.EndsWith("\\"))
                                {
                                    Directory.CreateDirectory(destPath);
                                }
                                else
                                {
                                    string parent = Path.GetDirectoryName(destPath);
                                    if (!string.IsNullOrEmpty(parent)) Directory.CreateDirectory(parent);
                                    entry.ExtractToFile(destPath, true);
                                }
                                done++;
                                if (done % 15 == 0 || done == total)
                                {
                                    int pct = 15 + (int)(done * 70.0 / total);
                                    SetProgress(pct, string.Format("正在解压程序文件 ({0}/{1})...", done, total));
                                }
                            }
                        }
                    }

                    string exePath = Path.Combine(targetDir, ExeName);
                    string iconPath = Path.Combine(targetDir, "app_icon.ico");
                    _installedExe = exePath;

                    SetProgress(88, "正在创建快捷方式与卸载入口...");
                    WriteUninstallerAndRegistry(targetDir, exePath, iconPath);

                    if (wantDesktop)
                    {
                        string deskLnk = Path.Combine(
                            Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory),
                            AppName + ".lnk"
                        );
                        CreateShortcut(deskLnk, exePath, targetDir, iconPath, AppName + " - 长篇网文创作台");
                    }

                    if (wantStartMenu)
                    {
                        string startDir = Path.Combine(
                            Environment.GetFolderPath(Environment.SpecialFolder.Programs),
                            AppName
                        );
                        CreateShortcut(Path.Combine(startDir, AppName + ".lnk"), exePath, targetDir, iconPath, AppName);
                        CreateShortcut(
                            Path.Combine(startDir, "卸载 " + AppName + ".lnk"),
                            Path.Combine(targetDir, "卸载_墨枢作家助手.bat"),
                            targetDir,
                            iconPath,
                            "卸载 " + AppName
                        );
                    }

                    Program.RefreshShellIcons();
                    SetProgress(100, "安装完成！已创建快捷方式并刷新图标。");
                });

                _installed = true;
                _installBtn.Text = "完成";
                _installBtn.Enabled = true;
                _closeBtn.Text = "退出";
            }
            catch (Exception ex)
            {
                MessageBox.Show(this, "安装失败：" + ex.Message, AppName, MessageBoxButtons.OK, MessageBoxIcon.Error);
                _installBtn.Enabled = true;
                _browseBtn.Enabled = true;
                _dirBox.Enabled = true;
                _desktopChk.Enabled = true;
                _startMenuChk.Enabled = true;
                SetProgress(0, "安装中断，请检查目录权限或关闭占用程序后重试。");
            }
        }
    }
}
