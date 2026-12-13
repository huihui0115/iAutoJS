package main

import (
	"bufio"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// 查找项目根目录（兼容从项目根目录、dist/ 目录或任意工作目录双击启动）
func locateProjectRoot() (string, error) {
	candidates := []string{}
	if exePath, err := os.Executable(); err == nil {
		exeDir := filepath.Dir(exePath)
		candidates = append(candidates, exeDir, filepath.Dir(exeDir), filepath.Dir(filepath.Dir(exeDir)))
	}
	if wd, err := os.Getwd(); err == nil {
		candidates = append(candidates, wd, filepath.Dir(wd))
	}

	for _, dir := range candidates {
		script := filepath.Join(dir, "tools", "oneclick_activator.py")
		if _, err := os.Stat(script); err == nil {
			return dir, nil
		}
	}
	return "", fmt.Errorf("未找到 tools/oneclick_activator.py，请将本程序放在项目根目录或 dist 目录下运行")
}

func locatePython(root string) string {
	venvPy := filepath.Join(root, ".venv", "Scripts", "python.exe")
	if _, err := os.Stat(venvPy); err == nil {
		return venvPy
	}
	return "python"
}

func runPythonActivator(root string, extraArgs ...string) int {
	py := locatePython(root)
	script := filepath.Join(root, "tools", "oneclick_activator.py")
	args := append([]string{script}, extraArgs...)

	cmd := exec.Command(py, args...)
	cmd.Dir = root
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	cmd.Stdin = os.Stdin

	if err := cmd.Run(); err != nil {
		if exitErr, ok := err.(*exec.ExitError); ok {
			return exitErr.ExitCode()
		}
		fmt.Fprintf(os.Stderr, "执行异常: %v\n", err)
		return 1
	}
	return 0
}

func main() {
	root, err := locateProjectRoot()
	if err != nil {
		fmt.Println("❌ 启动错误:", err)
		fmt.Println("按回车键退出...")
		bufio.NewReader(os.Stdin).ReadBytes('\n')
		os.Exit(1)
	}

	// 启动菜单时自动确保电脑后台 :9101 无线重开自激活反射守护就绪
	{
		py := locatePython(root)
		srv := filepath.Join(root, "tools", "cloud_server_demo.py")
		_ = exec.Command(py, srv, "--ensure-relay-daemon").Run()
	}

	// 支持命令行非交互直跑: iAutoJS-Activator.exe --auto 或 --studio
	if len(os.Args) > 1 {
		arg := os.Args[1]
		if arg == "--auto" {
			os.Exit(runPythonActivator(root))
		}
		if arg == "--studio" {
			os.Exit(runPythonActivator(root, "--open-studio"))
		}
		os.Exit(runPythonActivator(root, os.Args[1:]...))
	}

	reader := bufio.NewReader(os.Stdin)
	for {
		fmt.Println()
		fmt.Println("╔══════════════════════════════════════════════════════════╗")
		fmt.Println("║     iAutoJS v0.5.0 Windows 一键激活与脚本包服务器助手    ║")
		fmt.Println("╠══════════════════════════════════════════════════════════╣")
		fmt.Println("║  ⚡ 后台无线重开自激活反射镜 (:9101) 已自动静默就绪      ║")
		fmt.Println("╠══════════════════════════════════════════════════════════╣")
		fmt.Println("║  [1] ⚡ 一键激活手机脱机驱动 (自动写入杀后台重开自激活)  ║")
		fmt.Println("║  [2] 💻 一键激活 + 打开电脑可视化 Web Studio (USB零延迟) ║")
		fmt.Println("║  [3] 📦 启动脚本包编号下载 & 云控 & 反射服务器 (:9100)   ║")
		fmt.Println("║  [4] 🔍 运行 Stage 0 完整真机底层协议体检报告            ║")
		fmt.Println("║  [5] 🔐 全权限重签安装 + 激活 (启用单包4G/5G离线自回环)  ║")
		fmt.Println("║  [0] 退出程序 (后台 :9101 无线自激活守护保持常驻)        ║")
		fmt.Println("╚══════════════════════════════════════════════════════════╝")
		fmt.Print("请输入选项编号 (直接按回车默认执行 [1]): ")

		line, _ := reader.ReadString('\n')
		choice := strings.TrimSpace(line)
		if choice == "" {
			choice = "1"
		}

		switch choice {
		case "1":
			runPythonActivator(root)
		case "2":
			runPythonActivator(root, "--open-studio")
		case "3":
			py := locatePython(root)
			srv := filepath.Join(root, "tools", "cloud_server_demo.py")
			cmd := exec.Command(py, srv)
			cmd.Dir = root
			cmd.Stdout = os.Stdout
			cmd.Stderr = os.Stderr
			cmd.Stdin = os.Stdin
			_ = cmd.Run()
		case "4":
			py := locatePython(root)
			probe := filepath.Join(root, "tools", "stage0_probe", "probe.py")
			cmd := exec.Command(py, probe, "--mount")
			cmd.Dir = root
			cmd.Stdout = os.Stdout
			cmd.Stderr = os.Stderr
			_ = cmd.Run()
		case "5":
			py := locatePython(root)
			signer := filepath.Join(root, "tools", "iauto_signer.py")
			cmd := exec.Command(py, signer)
			cmd.Dir = root
			cmd.Stdout = os.Stdout
			cmd.Stderr = os.Stderr
			cmd.Stdin = os.Stdin
			_ = cmd.Run()
		case "0", "q", "Q", "exit":
			return
		default:
			fmt.Println("无效选项，请重新输入。")
		}
	}
}
