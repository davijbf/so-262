#!/usr/bin/env bash
# ==============================================================================
# Roteiro Prático Completo - Capítulo 7: Virtualização e Contêineres
# Compatibilidade: Ubuntu 24.04 LTS / Linux Mint 22.3
# Arquivo de saída padrão: resultado.txt
#   (caso já exista, gera automaticamente resultado_YYYYMMDD_HHMMSS.txt)
# ==============================================================================

set -Eeuo pipefail
IFS=$'\n\t'
umask 077
export LC_ALL=C

# Reexecuta com privilégios administrativos antes de abrir log/traps
if [[ "${EUID}" -ne 0 ]]; then
    exec sudo -- bash "$0" "$@"
fi

REAL_USER="${SUDO_USER:-root}"
REAL_HOME="$(getent passwd "$REAL_USER" | cut -d: -f6)"
if [[ -z "$REAL_HOME" ]]; then
    REAL_HOME="/root"
fi

# ------------------------------------------------------------------------------
# Configurações ajustáveis
# ------------------------------------------------------------------------------
MIN_RAM_MIB="${MIN_RAM_MIB:-4096}"
MIN_DISK_MIB="${MIN_DISK_MIB:-20480}"
CRITICAL_DISK_MIB="${CRITICAL_DISK_MIB:-6144}"
BENCH_RUNS="${BENCH_RUNS:-5}"
GUEST_LOGIN_TIMEOUT="${GUEST_LOGIN_TIMEOUT:-240}"
GUEST_TCG_LOGIN_TIMEOUT="${GUEST_TCG_LOGIN_TIMEOUT:-360}"
GUEST_CMD_TIMEOUT="${GUEST_CMD_TIMEOUT:-240}"
BALLOON_WAIT_SEC="${BALLOON_WAIT_SEC:-6}"
DOCKER_MEM_LIMIT="${DOCKER_MEM_LIMIT:-256m}"
GUEST_ACCESS_MODE="${GUEST_ACCESS_MODE:-console}" # console | agent | ssh | auto
GUEST_SSH_HOST="${GUEST_SSH_HOST:-}"
GUEST_SSH_USER="${GUEST_SSH_USER:-root}"
GUEST_SSH_KEY="${GUEST_SSH_KEY:-}"

# ------------------------------------------------------------------------------
# Arquivo de saída determinístico sem sobrescrita acidental
# ------------------------------------------------------------------------------
DEFAULT_OUTPUT_FILE="resultado.txt"
if [[ -n "${OUTPUT_FILE:-}" ]]; then
    :
elif [[ -e "$DEFAULT_OUTPUT_FILE" ]]; then
    OUTPUT_FILE="resultado_$(date +%Y%m%d_%H%M%S).txt"
else
    OUTPUT_FILE="$DEFAULT_OUTPUT_FILE"
fi

touch -- "$OUTPUT_FILE"
exec > >(tee -a "$OUTPUT_FILE") 2>&1

# ------------------------------------------------------------------------------
# Estado do laboratório e rastreamento explícito de recursos criados
# ------------------------------------------------------------------------------
TAREFA_1_STATUS="FALHA"
TAREFA_2_STATUS="FALHA"
TAREFA_3_STATUS="FALHA"
TAREFA_4_STATUS="FALHA"
TAREFA_5_STATUS="FALHA"

CREATED_VM_DEMO=0
CREATED_VM_TCG=0
CREATED_CONTAINER=0
CLEANUP_DONE=0
SUMMARY_PRINTED=0

# Medições da VM logo após o boot (antes das Tarefas 3 e 4)
BOOT_DOMMEMSTAT=""
BOOT_GUEST_FREE=""
BOOT_SYSTEMD=""
VM_BOOT_WALL_SEC=""

DISK_TEST="/tmp/test_disk.qcow2"
DISK_VM_DEMO="/tmp/vm_demo.qcow2"
DISK_VM_TCG="/tmp/vm_tcg.qcow2"
DISK_VIRTIO_DED="/tmp/lab_virtio_disk.raw"
DISK_SATA_DED="/tmp/lab_sata_disk.raw"
HOST_SSD_REF="/tmp/lab_host_ssd_ref.bin"
GUEST_PASS_FILE=""
GUEST_PASS=""

TEMP_FILES=(
    "$DISK_TEST"
    "$DISK_VM_DEMO"
    "$DISK_VM_TCG"
    "$DISK_VIRTIO_DED"
    "$DISK_SATA_DED"
    "$HOST_SSD_REF"
)

# ------------------------------------------------------------------------------
# Funções auxiliares de log, confirmação e permissões
# ------------------------------------------------------------------------------
log_ok()   { printf '[OK] %s\n' "$*"; }
log_warn() { printf '[AVISO] %s\n' "$*"; }
log_err()  { printf '[ERRO] %s\n' "$*" >&2; }

confirm_continue() {
    local prompt="$1"
    local reply=""
    if [[ -t 0 ]]; then
        printf '%s [s/N]: ' "$prompt"
        read -r reply || return 1
        case "$reply" in
            s|S|sim|SIM|y|Y) return 0 ;;
            *) return 1 ;;
        esac
    else
        if [[ "${LAB_NONINTERACTIVE_YES:-0}" == "1" ]]; then
            log_warn "Modo não interativo autorizado (LAB_NONINTERACTIVE_YES=1): prosseguindo."
            return 0
        fi
        log_err "Execução sem terminal interativo para confirmar: $prompt"
        return 1
    fi
}

set_libvirt_disk_perms() {
    local disk_path="$1"
    if id -u libvirt-qemu >/dev/null 2>&1; then
        chown -- libvirt-qemu:kvm "$disk_path"
        chmod -- 0660 "$disk_path"
    else
        chmod -- 0660 "$disk_path"
    fi
}

vm_exists() {
    local vm_name="$1"
    virsh dominfo "$vm_name" >/dev/null 2>&1
}

vm_state() {
    local vm_name="$1"
    virsh domstate "$vm_name" 2>/dev/null | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

wait_vm_inactive() {
    local vm_name="$1"
    local max_wait="${2:-30}"
    local elapsed=0
    while [[ "$elapsed" -lt "$max_wait" ]]; do
        if [[ "$(vm_state "$vm_name")" == "shut off" ]] || ! vm_exists "$vm_name"; then
            return 0
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    return 1
}

wait_vm_running() {
    local vm_name="$1"
    local max_wait="${2:-30}"
    local elapsed=0
    while [[ "$elapsed" -lt "$max_wait" ]]; do
        if [[ "$(vm_state "$vm_name")" == "running" ]]; then
            return 0
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    return 1
}

print_final_summary() {
    if [[ "$SUMMARY_PRINTED" -eq 1 ]]; then
        return 0
    fi
    SUMMARY_PRINTED=1

    printf '\n================================================================================\n'
    printf 'Tarefas concluídas:\n'
    printf 'Tarefa 1: %s\n' "$TAREFA_1_STATUS"
    printf 'Tarefa 2: %s\n' "$TAREFA_2_STATUS"
    printf 'Tarefa 3: %s\n' "$TAREFA_3_STATUS"
    printf 'Tarefa 4: %s\n' "$TAREFA_4_STATUS"
    printf 'Tarefa 5: %s\n' "$TAREFA_5_STATUS"
    printf 'Arquivo de saída: %s\n' "$OUTPUT_FILE"

    if [[ "$TAREFA_1_STATUS" == "OK" && \
          "$TAREFA_2_STATUS" == "OK" && \
          "$TAREFA_3_STATUS" == "OK" && \
          "$TAREFA_4_STATUS" == "OK" && \
          "$TAREFA_5_STATUS" == "OK" ]]; then
        printf '\nLABORATÓRIO CONCLUÍDO COM SUCESSO!\n'
    else
        printf '\nLABORATÓRIO FINALIZADO COM PENDÊNCIAS OU FALHAS (verifique o resumo acima).\n'
    fi
    printf '================================================================================\n'
}

cleanup() {
    local exit_code=$?
    trap - ERR EXIT
    if [[ "$CLEANUP_DONE" -eq 1 ]]; then
        exit "$exit_code"
    fi
    CLEANUP_DONE=1

    printf '\n[Limpeza] Iniciando desalocação controlada dos recursos criados pelo script...\n'

    # 1. Remover contêiner criado pelo script
    if [[ "$CREATED_CONTAINER" -eq 1 ]]; then
        if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -Fxq 'test_container'; then
            if docker rm -f test_container >/dev/null 2>&1; then
                log_ok "Contêiner 'test_container' removido."
            else
                log_warn "Não foi possível remover o contêiner 'test_container'."
            fi
        fi
    fi

    # 2. Destruir e remover definição apenas das VMs criadas pelo script
    if [[ "$CREATED_VM_TCG" -eq 1 ]] && vm_exists "vm_tcg"; then
        if [[ "$(vm_state "vm_tcg")" == "running" ]]; then
            virsh destroy vm_tcg >/dev/null 2>&1 || log_warn "Falha ao encerrar vm_tcg."
        fi
        virsh undefine vm_tcg >/dev/null 2>&1 || log_warn "Falha ao remover definição de vm_tcg."
    fi

    if [[ "$CREATED_VM_DEMO" -eq 1 ]] && vm_exists "vm_demo"; then
        if [[ "$(vm_state "vm_demo")" == "running" ]]; then
            virsh destroy vm_demo >/dev/null 2>&1 || log_warn "Falha ao encerrar vm_demo."
        fi
        virsh undefine vm_demo >/dev/null 2>&1 || log_warn "Falha ao remover definição de vm_demo."
    fi

    # 3. Remover apenas arquivos temporários explícitos criados pelo script
    local f
    for f in "${TEMP_FILES[@]}"; do
        if [[ -n "$f" && -f "$f" ]]; then
            rm -f -- "$f"
        fi
    done
    if [[ -n "$GUEST_PASS_FILE" && -f "$GUEST_PASS_FILE" ]]; then
        rm -f -- "$GUEST_PASS_FILE"
    fi

    # 4. Confirmar remoção dos recursos
    local leftover=0
    if [[ "$CREATED_CONTAINER" -eq 1 ]] && docker ps -a --format '{{.Names}}' 2>/dev/null | grep -Fxq 'test_container'; then
        log_warn "Contêiner 'test_container' ainda consta no Docker."
        leftover=1
    fi
    if [[ "$CREATED_VM_DEMO" -eq 1 ]] && vm_exists "vm_demo"; then
        log_warn "VM 'vm_demo' ainda consta no libvirt."
        leftover=1
    fi
    if [[ "$CREATED_VM_TCG" -eq 1 ]] && vm_exists "vm_tcg"; then
        log_warn "VM 'vm_tcg' ainda consta no libvirt."
        leftover=1
    fi
    for f in "${TEMP_FILES[@]}"; do
        if [[ -e "$f" ]]; then
            log_warn "Arquivo temporário ainda presente: $f"
            leftover=1
        fi
    done

    if [[ "$leftover" -eq 0 ]]; then
        log_ok "Limpeza confirmada: recursos temporários removidos e evidências preservadas em '$OUTPUT_FILE'."
    fi

    print_final_summary

    # Ajusta dono do arquivo de resultado mantendo permissão restrita (0600)
    if [[ "$REAL_USER" != "root" && -f "$OUTPUT_FILE" ]]; then
        chown -- "${REAL_USER}:${REAL_USER}" "$OUTPUT_FILE" 2>/dev/null || true
    fi

    sleep 0.2
    exit "$exit_code"
}

on_error() {
    local line_no="$1"
    local cmd="$2"
    log_err "Falha inesperada na linha ${line_no} ao executar: ${cmd}"
}

trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR
trap cleanup EXIT

# ------------------------------------------------------------------------------
# Acesso às VMs (Serial Console melhorado + alternativas Guest Agent / SSH)
# ------------------------------------------------------------------------------
run_in_guest_console() {
    local vm_name="$1"
    local cmd="$2"
    local login_timeout="${3:-$GUEST_LOGIN_TIMEOUT}"
    local cmd_timeout="${4:-$GUEST_CMD_TIMEOUT}"

    GUEST_PASS="$GUEST_PASS" python3 - "$vm_name" "$cmd" "$login_timeout" "$cmd_timeout" << 'PYEOF'
import os
import pexpect
import re
import sys
import time

vm = sys.argv[1]
command = sys.argv[2]
login_timeout = int(sys.argv[3])
cmd_timeout = int(sys.argv[4])
password = os.environ.get("GUEST_PASS", "")

if not password:
    print("[ERRO] Senha temporária do guest não configurada no ambiente.", file=sys.stderr)
    sys.exit(2)

child = pexpect.spawn("virsh", ["console", "--force", vm], timeout=cmd_timeout)
logged_in = False
auth_failures = 0
max_auth_failures = 2
poll_interval = 4
max_polls = max(1, login_timeout // poll_interval)
enter_sent = 0
max_enter_sends = 30

prompt_re = r"root@[^:#\r\n]+:[^#\r\n]*#"
login_re = r"[A-Za-z0-9._-]+ login:"

try:
    child.sendline("")
    for _ in range(max_polls):
        idx = child.expect(
            [
                pexpect.TIMEOUT,
                login_re,
                prompt_re,
                r"Password:",
                r"Login incorrect|Authentication failure",
                pexpect.EOF,
            ],
            timeout=poll_interval,
        )
        if idx == 1:
            time.sleep(0.4)
            child.sendline("root")
            pw_idx = child.expect([r"Password:", prompt_re, pexpect.TIMEOUT, pexpect.EOF], timeout=20)
            if pw_idx == 0:
                time.sleep(0.3)
                child.sendline(password)
                res_idx = child.expect(
                    [prompt_re, r"Login incorrect|Authentication failure", pexpect.TIMEOUT, pexpect.EOF],
                    timeout=30,
                )
                if res_idx == 0:
                    logged_in = True
                    break
                elif res_idx == 1:
                    auth_failures += 1
                    if auth_failures >= max_auth_failures:
                        print(f"[ERRO] Falha de autenticação no console serial da VM {vm}.", file=sys.stderr)
                        sys.exit(1)
                else:
                    print(f"[ERRO] Tempo esgotado aguardando prompt após envio de credenciais na VM {vm}.", file=sys.stderr)
                    sys.exit(1)
            elif pw_idx == 1:
                logged_in = True
                break
            else:
                print(f"[ERRO] Console da VM {vm} não respondeu após envio do usuário.", file=sys.stderr)
                sys.exit(1)
        elif idx == 2:
            logged_in = True
            break
        elif idx == 3:
            child.sendcontrol("c")
            time.sleep(0.5)
        elif idx == 4:
            auth_failures += 1
            if auth_failures >= max_auth_failures:
                print(f"[ERRO] Autenticação rejeitada na VM {vm}.", file=sys.stderr)
                sys.exit(1)
        elif idx == 5:
            print(f"[ERRO] Conexão serial encerrada inesperadamente (EOF) na VM {vm}.", file=sys.stderr)
            sys.exit(1)
        else:
            if enter_sent < max_enter_sends:
                child.sendline("")
                enter_sent += 1

    if not logged_in:
        print(f"[ERRO] Timeout ({login_timeout}s) aguardando login autenticado na VM {vm}.", file=sys.stderr)
        sys.exit(1)

    time.sleep(0.3)
    wrapped = (
        'printf "__BEG""IN_MARK__\\n"; '
        f'( {command} ) 2>&1; '
        '__lab_rc=$?; '
        'printf "\\n__RC__:%d\\n__DO""NE_MARK__\\n" "$__lab_rc"'
    )
    child.sendline(wrapped)

    begin_idx = child.expect(["__BEGIN_MARK__", pexpect.TIMEOUT, pexpect.EOF], timeout=30)
    if begin_idx != 0:
        print(f"[ERRO] Marcador inicial não recebido ao executar comando na VM {vm}.", file=sys.stderr)
        sys.exit(1)

    done_idx = child.expect(["__DONE_MARK__", pexpect.TIMEOUT, pexpect.EOF], timeout=cmd_timeout)
    if done_idx != 0:
        print(f"[ERRO] Marcador final não recebido (timeout {cmd_timeout}s) na VM {vm}.", file=sys.stderr)
        sys.exit(1)

    raw = child.before.decode("utf-8", errors="replace")
    clean = re.sub(r"\x1b\[[0-9;?]*[ -/]*[@-~]", "", raw).replace("\r", "")
    match = re.search(r"__RC__:(\d+)\s*$", clean)
    if not match:
        print(f"[ERRO] Código de retorno ausente na saída da VM {vm}.", file=sys.stderr)
        sys.exit(1)

    remote_rc = int(match.group(1))
    output_body = clean[:match.start()].strip()
    if output_body:
        print(output_body)
    sys.exit(remote_rc)
finally:
    try:
        child.sendcontrol("]")
    except Exception:
        pass
    child.close(force=True)
PYEOF
}

run_in_guest_agent() {
    local vm_name="$1"
    local cmd="$2"
    local cmd_timeout="${3:-$GUEST_CMD_TIMEOUT}"

    python3 - "$vm_name" "$cmd" "$cmd_timeout" << 'PYEOF'
import base64
import json
import subprocess
import sys
import time

vm = sys.argv[1]
command = sys.argv[2]
timeout = int(sys.argv[3])

payload = json.dumps({
    "execute": "guest-exec",
    "arguments": {
        "path": "/bin/bash",
        "arg": ["-lc", command],
        "capture-output": True,
    },
})

proc = subprocess.run(
    ["virsh", "qemu-agent-command", vm, payload],
    capture_output=True,
    text=True,
)
if proc.returncode != 0:
    print(f"[ERRO] QEMU Guest Agent indisponível na VM {vm}: {proc.stderr.strip()}", file=sys.stderr)
    sys.exit(1)

pid = json.loads(proc.stdout)["return"]["pid"]
status_payload = json.dumps({"execute": "guest-exec-status", "arguments": {"pid": pid}})
deadline = time.time() + timeout

while time.time() < deadline:
    st = subprocess.run(
        ["virsh", "qemu-agent-command", vm, status_payload],
        capture_output=True,
        text=True,
    )
    if st.returncode != 0:
        print(f"[ERRO] Falha consultando status do guest-exec na VM {vm}.", file=sys.stderr)
        sys.exit(1)
    data = json.loads(st.stdout)["return"]
    if data.get("exited"):
        out = base64.b64decode(data.get("out-data", "")).decode("utf-8", errors="replace")
        err = base64.b64decode(data.get("err-data", "")).decode("utf-8", errors="replace")
        combined = (out + err).strip()
        if combined:
            print(combined)
        sys.exit(int(data.get("exitcode", 1)))
    time.sleep(0.5)

print(f"[ERRO] Timeout ({timeout}s) no QEMU Guest Agent da VM {vm}.", file=sys.stderr)
sys.exit(1)
PYEOF
}

run_in_guest_ssh() {
    local cmd="$1"
    if [[ -z "$GUEST_SSH_HOST" ]]; then
        log_err "GUEST_SSH_HOST não definido para modo SSH."
        return 1
    fi
    local ssh_opts=(-o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new)
    if [[ -n "$GUEST_SSH_KEY" ]]; then
        ssh_opts+=(-i "$GUEST_SSH_KEY")
    fi
    ssh "${ssh_opts[@]}" "${GUEST_SSH_USER}@${GUEST_SSH_HOST}" -- "$cmd"
}

run_in_guest() {
    local vm_name="$1"
    local cmd="$2"
    local login_timeout="${3:-$GUEST_LOGIN_TIMEOUT}"
    local cmd_timeout="${4:-$GUEST_CMD_TIMEOUT}"

    case "$GUEST_ACCESS_MODE" in
        agent)
            run_in_guest_agent "$vm_name" "$cmd" "$cmd_timeout"
            ;;
        ssh)
            run_in_guest_ssh "$cmd"
            ;;
        auto)
            if virsh qemu-agent-command "$vm_name" '{"execute":"guest-ping"}' >/dev/null 2>&1; then
                run_in_guest_agent "$vm_name" "$cmd" "$cmd_timeout"
            else
                run_in_guest_console "$vm_name" "$cmd" "$login_timeout" "$cmd_timeout"
            fi
            ;;
        console|*)
            run_in_guest_console "$vm_name" "$cmd" "$login_timeout" "$cmd_timeout"
            ;;
    esac
}

# ------------------------------------------------------------------------------
# Verificações iniciais: pacotes, serviços, recursos mínimos e conflitos
# ------------------------------------------------------------------------------
check_packages_and_commands() {
    local required_packages=(
        qemu-system-x86
        libvirt-daemon-system
        libvirt-clients
        bridge-utils
        virt-manager
        virtinst
        cpu-checker
        sysbench
        iperf3
        docker.io
        libguestfs-tools
        python3-pexpect
        curl
    )

    local missing_or_broken=()
    local pkg pkg_status
    for pkg in "${required_packages[@]}"; do
        pkg_status="$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true)"
        if [[ "$pkg_status" != "install ok installed" ]]; then
            missing_or_broken+=("$pkg")
        fi
    done

    if [[ ${#missing_or_broken[@]} -gt 0 ]]; then
        log_warn "Pacotes ausentes ou incompletos identificados: ${missing_or_broken[*]}"
        if confirm_continue "Deseja instalar/reparar esses pacotes via apt?"; then
            apt-get update
            apt-get install -y -- "${missing_or_broken[@]}"
            log_ok "Instalação de pacotes concluída."
        else
            log_err "Instalação recusada pelo usuário. Não é possível prosseguir sem os pacotes necessários."
            exit 1
        fi
    else
        log_ok "Todos os pacotes dpkg requeridos estão instalados e íntegros."
    fi

    local critical_cmds=(
        virsh
        virt-install
        qemu-img
        sysbench
        docker
        virt-customize
        kvm-ok
        python3
        curl
    )
    local cmd
    for cmd in "${critical_cmds[@]}"; do
        if command -v "$cmd" >/dev/null 2>&1; then
            log_ok "Comando crítico disponível: $cmd ($(command -v "$cmd"))"
        else
            log_err "Comando crítico não encontrado no PATH: $cmd"
            exit 1
        fi
    done
}

check_min_resources_and_services() {
    printf '\n--- Verificação de Recursos Mínimos e Serviços ---\n'

    # 1. Privilégios administrativos
    if [[ "${EUID}" -eq 0 ]]; then
        log_ok "Privilégios administrativos confirmados (root / sudo)."
    else
        log_err "Este script requer privilégios administrativos."
        exit 1
    fi

    # 2. Virtualização por hardware habilitada
    if grep -Eq '(vmx|svm)' /proc/cpuinfo; then
        log_ok "Extensão de virtualização de CPU (VT-x/AMD-V) detectada em /proc/cpuinfo."
    else
        log_err "Virtualização por hardware (VT-x/AMD-V) não detectada na CPU."
        exit 1
    fi

    # 3. /dev/kvm disponível
    if [[ -e /dev/kvm && -r /dev/kvm && -w /dev/kvm ]]; then
        log_ok "Dispositivo /dev/kvm disponível e acessível."
    else
        log_err "Dispositivo /dev/kvm indisponível ou sem acesso."
        exit 1
    fi

    # 4. Serviço libvirtd ativo
    if ! systemctl is-active --quiet libvirtd; then
        log_warn "Serviço libvirtd não está ativo. Tentando iniciar..."
        systemctl start libvirtd || true
    fi
    if systemctl is-active --quiet libvirtd; then
        log_ok "Serviço libvirtd ativo."
    else
        log_err "Serviço libvirtd inativo. Inicie o serviço antes de executar o laboratório."
        exit 1
    fi

    # 5. Serviço Docker ativo
    if ! systemctl is-active --quiet docker; then
        log_warn "Serviço docker não está ativo. Tentando iniciar..."
        systemctl start docker || true
    fi
    if systemctl is-active --quiet docker; then
        log_ok "Serviço docker ativo."
    else
        log_err "Serviço docker inativo. Inicie o serviço antes de executar o laboratório."
        exit 1
    fi

    # 6. Rede default do libvirt
    local net_info
    net_info="$(virsh net-info default 2>/dev/null || true)"
    if grep -Eq 'Active:[[:space:]]+yes' <<< "$net_info"; then
        log_ok "Rede virtual 'default' do libvirt ativa."
    else
        log_warn "Rede virtual 'default' do libvirt inativa. Tentando ativar..."
        if virsh net-start default >/dev/null 2>&1; then
            log_ok "Rede virtual 'default' ativada."
        else
            log_err "Não foi possível ativar a rede 'default' do libvirt."
            exit 1
        fi
    fi

    # 7. Memória RAM disponível (~4 GiB recomendados)
    local avail_ram_mib
    avail_ram_mib="$(awk '/MemAvailable:/ {print int($2/1024)}' /proc/meminfo)"
    if [[ "$avail_ram_mib" -ge "$MIN_RAM_MIB" ]]; then
        log_ok "RAM disponível: ${avail_ram_mib} MiB (mínimo recomendado: ${MIN_RAM_MIB} MiB)."
    else
        log_warn "RAM disponível (${avail_ram_mib} MiB) abaixo do mínimo recomendado (${MIN_RAM_MIB} MiB)."
        if ! confirm_continue "A memória livre está abaixo de 4 GiB. Deseja continuar mesmo assim?"; then
            log_err "Execução interrompida pelo usuário devido à RAM disponível abaixo do recomendado."
            exit 1
        fi
    fi

    # 8. Espaço livre em disco (~20 GiB recomendados)
    local free_tmp_mib
    free_tmp_mib="$(df -Pm /tmp | awk 'NR==2 {print $4}')"
    if [[ "$free_tmp_mib" -ge "$MIN_DISK_MIB" ]]; then
        log_ok "Espaço livre em /tmp: ${free_tmp_mib} MiB (mínimo recomendado: ${MIN_DISK_MIB} MiB)."
    elif [[ "$free_tmp_mib" -ge "$CRITICAL_DISK_MIB" ]]; then
        log_warn "Espaço livre em /tmp (${free_tmp_mib} MiB) abaixo do mínimo recomendado (${MIN_DISK_MIB} MiB)."
        if ! confirm_continue "O espaço livre em disco está abaixo de 20 GiB. Deseja continuar mesmo assim?"; then
            log_err "Execução interrompida pelo usuário devido ao espaço em disco."
            exit 1
        fi
    else
        log_err "Espaço livre insuficiente em /tmp (${free_tmp_mib} MiB < ${CRITICAL_DISK_MIB} MiB críticos)."
        exit 1
    fi
}

check_existing_resources() {
    local conflicts=()
    if vm_exists "vm_demo"; then conflicts+=("VM 'vm_demo'"); fi
    if vm_exists "vm_tcg"; then conflicts+=("VM 'vm_tcg'"); fi
    if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -Fxq 'test_container'; then
        conflicts+=("Contêiner 'test_container'")
    fi

    if [[ ${#conflicts[@]} -gt 0 ]]; then
        log_warn "Recursos de laboratório já existentes detectados: ${conflicts[*]}"
        if ! confirm_continue "Deseja substituir (destruir e recriar) esses recursos existentes?"; then
            log_err "Execução cancelada para preservar recursos existentes."
            exit 1
        fi
        local vm
        for vm in vm_demo vm_tcg; do
            if vm_exists "$vm"; then
                if [[ "$(vm_state "$vm")" == "running" ]]; then
                    virsh destroy "$vm" >/dev/null
                fi
                virsh undefine "$vm" >/dev/null
                log_ok "VM pré-existente '$vm' removida."
            fi
        done
        if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -Fxq 'test_container'; then
            docker rm -f test_container >/dev/null
            log_ok "Contêiner pré-existente 'test_container' removido."
        fi
    fi

    local f
    for f in "${TEMP_FILES[@]}"; do
        if [[ -e "$f" ]]; then
            rm -f -- "$f"
        fi
    done
}

# ------------------------------------------------------------------------------
# Helpers de provisionamento e verificação das VMs
# ------------------------------------------------------------------------------
detect_os_variant() {
    local variants
    variants="$(osinfo-query os short-id 2>/dev/null || true)"
    if grep -qw 'ubuntu24.04' <<< "$variants"; then
        printf 'ubuntu24.04'
    elif grep -qw 'ubuntu22.04' <<< "$variants"; then
        printf 'ubuntu22.04'
    else
        printf 'generic'
    fi
}

prepare_base_disks() {
    printf '\n[Infraestrutura] Preparando imagem base e discos virtuais...\n'

    local cache_dir="${REAL_HOME}/.cache/lab_vm"
    local image_cache="${cache_dir}/ubuntu-cloud.img"
    if [[ ! -f "$image_cache" && -f "/root/.cache/lab_vm/ubuntu-cloud.img" ]]; then
        image_cache="/root/.cache/lab_vm/ubuntu-cloud.img"
    fi

    mkdir -p -- "$cache_dir"
    if [[ "$REAL_USER" != "root" && "$cache_dir" == "${REAL_HOME}"* ]]; then
        chown -- "${REAL_USER}:${REAL_USER}" "$cache_dir"
    fi

    if [[ ! -f "$image_cache" ]]; then
        printf '[*] Baixando imagem base Ubuntu 24.04 Minimal Cloud...\n'
        curl -fL -# -o "${image_cache}.tmp" \
            "https://cloud-images.ubuntu.com/minimal/releases/noble/release/ubuntu-24.04-minimal-cloudimg-amd64.img"
        mv -- "${image_cache}.tmp" "$image_cache"
        if [[ "$REAL_USER" != "root" && "$image_cache" == "${REAL_HOME}"* ]]; then
            chown -- "${REAL_USER}:${REAL_USER}" "$image_cache"
        fi
        log_ok "Imagem base baixada em $image_cache"
    else
        log_ok "Imagem base encontrada em cache local: $image_cache"
    fi

    printf 'Imagem base da VM: %s (Ubuntu 24.04 Minimal Cloud)\n' "$(basename "$image_cache")"
    qemu-img info "$image_cache" | grep -E 'file format|virtual size' || true

    # Senha efêmera gerada apenas em arquivo restrito (0600), nunca registrada no log
    GUEST_PASS_FILE="$(mktemp /tmp/lab_guest_pass.XXXXXX)"
    GUEST_PASS="$(python3 -c 'import secrets; print(secrets.token_urlsafe(18))')"
    printf '%s\n' "$GUEST_PASS" > "$GUEST_PASS_FILE"

    export LIBGUESTFS_BACKEND=direct

    cp -- "$image_cache" "$DISK_VM_DEMO"
    virt-customize -a "$DISK_VM_DEMO" \
        --root-password "file:${GUEST_PASS_FILE}" \
        --install sysbench >/dev/null

    cp -- "$DISK_VM_DEMO" "$DISK_VM_TCG"

    # Dois discos dedicados idênticos em formato raw (1536 MiB) para comparação limpa VirtIO vs SATA
    # (formato raw + cache=none,io=native evita cache de páginas do host e atalhos de clusters zerados do qcow2)
    truncate -s 1536M "$DISK_VIRTIO_DED"
    fallocate -l 1536M "$DISK_VIRTIO_DED"
    truncate -s 1536M "$DISK_SATA_DED"
    fallocate -l 1536M "$DISK_SATA_DED"

    set_libvirt_disk_perms "$DISK_VM_DEMO"
    set_libvirt_disk_perms "$DISK_VM_TCG"
    set_libvirt_disk_perms "$DISK_VIRTIO_DED"
    set_libvirt_disk_perms "$DISK_SATA_DED"

    log_ok "Discos virtuais preparados com sucesso."
}

verify_vm_mode() {
    local vm_name="$1"
    local expected_domain_type="$2" # kvm ou qemu
    local expected_accel="$3"       # kvm ou tcg

    local xml_out ps_out qemu_line
    xml_out="$(virsh dumpxml "$vm_name")"
    ps_out="$(ps -eo user,pid,pcpu,pmem,args)"
    qemu_line="$(grep -E "[q]emu-system.*guest=${vm_name}(,| )" <<< "$ps_out" || true)"

    printf -- '--- XML %s (esperado: domain type=%s) ---\n' "$vm_name" "$expected_domain_type"
    grep -E "domain type|<type|<emulator" <<< "$xml_out" || true
    printf -- '--- Processo QEMU de %s (parâmetros accel) ---\n' "$vm_name"
    printf '%s\n' "${qemu_line:-<processo não encontrado>}"

    local ok=1
    if grep -q "<domain type='${expected_domain_type}'" <<< "$xml_out"; then
        log_ok "${vm_name}: XML confirma <domain type='${expected_domain_type}'>."
    else
        log_err "${vm_name}: XML NÃO confirma <domain type='${expected_domain_type}'>."
        ok=0
    fi

    if [[ -n "$qemu_line" ]] && grep -Eq -- "-accel[[:space:]]+${expected_accel}([[:space:],]|$)" <<< "$qemu_line"; then
        if [[ "$expected_accel" == "tcg" ]] && grep -Eq -- "-accel[[:space:]]+kvm([[:space:],]|$)" <<< "$qemu_line"; then
            log_err "${vm_name}: processo QEMU apresenta '-accel kvm' indevidamente."
            ok=0
        else
            log_ok "${vm_name}: processo QEMU confirma acelerador '${expected_accel}'."
        fi
    else
        log_err "${vm_name}: evidência inconsistente no processo QEMU para acelerador '${expected_accel}'."
        ok=0
    fi

    [[ "$ok" -eq 1 ]]
}

run_sysbench_multi() {
    local label="$1"
    local vm_name="$2"
    local login_timeout="${3:-$GUEST_LOGIN_TIMEOUT}"

    printf '\n--- Benchmark CPU (%d execuções): %s ---\n' "$BENCH_RUNS" "$label"
    local sum_events="0"
    local sum_time="0"
    local completed=0
    local i out ev tt

    for ((i = 1; i <= BENCH_RUNS; i++)); do
        if [[ "$label" == "HOST" ]]; then
            out="$(sysbench cpu --cpu-max-prime=20000 run)"
        else
            if ! out="$(run_in_guest "$vm_name" "sysbench cpu --cpu-max-prime=20000 run" "$login_timeout" "$GUEST_CMD_TIMEOUT")"; then
                log_err "Falha na execução ${i}/${BENCH_RUNS} do sysbench em ${label}."
                return 1
            fi
        fi

        ev="$(awk '/events per second:/ {print $4}' <<< "$out")"
        tt="$(awk '/total time:/ {gsub("s","",$3); print $3}' <<< "$out")"
        if [[ -z "$ev" || -z "$tt" ]]; then
            log_err "Não foi possível extrair métricas do sysbench (${label}, execução ${i}/${BENCH_RUNS})."
            return 1
        fi

        printf 'Execução %d/%d -> events/s: %s | total time: %ss\n' "$i" "$BENCH_RUNS" "$ev" "$tt"
        sum_events="$(awk -v a="$sum_events" -v b="$ev" 'BEGIN {printf "%.6f", a + b}')"
        sum_time="$(awk -v a="$sum_time" -v b="$tt" 'BEGIN {printf "%.6f", a + b}')"
        completed=$((completed + 1))
    done

    local avg_ev avg_tt
    avg_ev="$(awk -v s="$sum_events" -v n="$completed" 'BEGIN {printf "%.2f", s / n}')"
    avg_tt="$(awk -v s="$sum_time" -v n="$completed" 'BEGIN {printf "%.4f", s / n}')"
    printf 'MÉDIA (%s) -> events/s: %s | total time: %ss\n' "$label" "$avg_ev" "$avg_tt"
}

run_host_ssd_ref() {
    local phase_label="$1"
    printf '\n--- Referência física do SSD no Host (%s, %d medições, iflag=direct) ---\n' "$phase_label" "$BENCH_RUNS"

    if [[ ! -f "$HOST_SSD_REF" ]]; then
        dd if=/dev/urandom of="$HOST_SSD_REF" bs=1M count=512 conv=fdatasync 2>&1 | tail -n 1
    fi

    printf 'Host Nativo (%s) [bs=1M] Aquecimento: %s\n' "$phase_label" \
        "$(dd if="$HOST_SSD_REF" of=/dev/null bs=1M iflag=direct 2>&1 | tail -n 1)"
    local h_i h_line h_b h_s h_sb="0" h_ss="0"
    for ((h_i = 1; h_i <= BENCH_RUNS; h_i++)); do
        h_line="$(dd if="$HOST_SSD_REF" of=/dev/null bs=1M iflag=direct 2>&1 | tail -n 1)"
        printf 'Host Nativo (%s) [bs=1M] Medição %d/%d: %s\n' "$phase_label" "$h_i" "$BENCH_RUNS" "$h_line"
        h_b="$(awk '{print $1}' <<< "$h_line")"
        h_s="$(awk -F',' '{gsub(/[^0-9.]/, "", $(NF-1)); print $(NF-1)}' <<< "$h_line")"
        h_sb="$(awk -v a="$h_sb" -v b="$h_b" 'BEGIN {printf "%.0f", a + b}')"
        h_ss="$(awk -v a="$h_ss" -v b="$h_s" 'BEGIN {printf "%.6f", a + b}')"
    done
    printf 'MÉDIA (Host Nativo %s [bs=1M], %d medições) -> tempo médio: %ss | taxa média: %s MiB/s\n' \
        "$phase_label" "$BENCH_RUNS" \
        "$(awk -v s="$h_ss" -v n="$BENCH_RUNS" 'BEGIN {printf "%.4f", s / n}')" \
        "$(awk -v b="$h_sb" -v s="$h_ss" 'BEGIN {printf "%.2f", (b / 1048576.0) / s}')"

    printf 'Host Nativo (%s) [bs=4K] Aquecimento: %s\n' "$phase_label" \
        "$(dd if="$HOST_SSD_REF" of=/dev/null bs=4K count=4096 iflag=direct 2>&1 | tail -n 1)"
    h_sb="0"; h_ss="0"
    for ((h_i = 1; h_i <= BENCH_RUNS; h_i++)); do
        h_line="$(dd if="$HOST_SSD_REF" of=/dev/null bs=4K count=4096 iflag=direct 2>&1 | tail -n 1)"
        printf 'Host Nativo (%s) [bs=4K] Medição %d/%d: %s\n' "$phase_label" "$h_i" "$BENCH_RUNS" "$h_line"
        h_b="$(awk '{print $1}' <<< "$h_line")"
        h_s="$(awk -F',' '{gsub(/[^0-9.]/, "", $(NF-1)); print $(NF-1)}' <<< "$h_line")"
        h_sb="$(awk -v a="$h_sb" -v b="$h_b" 'BEGIN {printf "%.0f", a + b}')"
        h_ss="$(awk -v a="$h_ss" -v b="$h_s" 'BEGIN {printf "%.6f", a + b}')"
    done
    printf 'MÉDIA (Host Nativo %s [bs=4K], %d medições) -> tempo médio: %ss | taxa média: %s MiB/s\n' \
        "$phase_label" "$BENCH_RUNS" \
        "$(awk -v s="$h_ss" -v n="$BENCH_RUNS" 'BEGIN {printf "%.4f", s / n}')" \
        "$(awk -v b="$h_sb" -v s="$h_ss" 'BEGIN {printf "%.2f", (b / 1048576.0) / s}')"
}

# ------------------------------------------------------------------------------
# Execução das 5 Tarefas do Laboratório
# ------------------------------------------------------------------------------
run_task_1() {
    printf '\n[Tarefa 1] Inspeção de Suporte de Hardware (VT-x / AMD-V)\n'
    local ok=1

    printf '\n>>> Passo 1.1: Verificação da capacidade KVM do Host (kvm-ok):\n'
    if ! kvm-ok; then
        log_err "kvm-ok indicou ausência de aceleração KVM."
        ok=0
    fi

    printf '\n>>> Passo 1.2: Contagem de flags de CPU (VMX/SVM) e detalhamento por linha:\n'
    local total_vmx_svm flags_vmx_svm vmx_flags_lines virt_line
    total_vmx_svm="$(awk '/(vmx|svm)/ {c++} END {print c+0}' /proc/cpuinfo)"
    flags_vmx_svm="$(awk '/^flags.*(vmx|svm)/ {c++} END {print c+0}' /proc/cpuinfo)"
    vmx_flags_lines="$(awk '/^vmx flags/ {c++} END {print c+0}' /proc/cpuinfo)"
    virt_line="$(lscpu | grep -i "Virtualization" || true)"

    printf 'Total de linhas com (vmx|svm): %s\n' "$total_vmx_svm"
    printf "Linhas '^flags' com vmx/svm: %s\n" "$flags_vmx_svm"
    printf "Linhas '^vmx flags': %s\n" "$vmx_flags_lines"
    printf '%s\n' "${virt_line:-Virtualization: não informado pelo lscpu}"

    if [[ "$ok" -eq 1 && "$flags_vmx_svm" -gt 0 ]]; then
        TAREFA_1_STATUS="OK"
        log_ok "Tarefa 1 validada."
    else
        TAREFA_1_STATUS="FALHA"
        log_err "Tarefa 1 falhou na verificação de suporte de hardware."
    fi
}

run_task_2() {
    printf '\n[Tarefa 2] Hipervisor Tipo 1 (KVM) vs. Host Nativo vs. Emulação QEMU/TCG\n'
    local os_variant
    os_variant="$(detect_os_variant)"

    printf '\n>>> Passo 2.1: Criação de imagem de disco de teste de 2 GB (%s):\n' "$DISK_TEST"
    qemu-img create -f qcow2 "$DISK_TEST" 2G

    # Ordem controlada: 1) HOST sem nenhuma VM ativa
    printf '\n>>> Passo 2.2: Benchmarks de CPU em ordem controlada (sem VMs concorrentes):\n'
    local host_ok=0 kvm_ok=0 tcg_ok=0 kvm_mode_ok=0 tcg_mode_ok=0

    if run_sysbench_multi "HOST" ""; then
        host_ok=1
    fi

    prepare_base_disks

    # 2) Criar e iniciar apenas vm_demo (KVM) com modelo de CPU igualado (qemu64)
    printf '\n[*] Criando e iniciando vm_demo (KVM) com vm_tcg inativa...\n'
    virt-install --connect qemu:///system \
        --name vm_demo \
        --memory 2048 \
        --vcpus 2 \
        --cpu qemu64,-svm \
        --disk "${DISK_VM_DEMO},device=disk,bus=virtio" \
        --disk "${DISK_VIRTIO_DED},format=raw,device=disk,bus=virtio,cache=none,driver.io=native" \
        --disk "${DISK_SATA_DED},format=raw,device=disk,bus=sata,cache=none,driver.io=native" \
        --os-variant "$os_variant" \
        --network network=default,model=virtio \
        --graphics none \
        --import \
        --noautoconsole >/dev/null
    CREATED_VM_DEMO=1

    if wait_vm_running "vm_demo" 30; then
        log_ok "VM 'vm_demo' está ativa (running)."
    else
        log_err "VM 'vm_demo' não entrou em estado running."
        TAREFA_2_STATUS="FALHA"
        return 1
    fi

    printf '\n>>> Passo 2.3a: Confirmação técnica de vm_demo (KVM):\n'
    virsh dominfo vm_demo
    if verify_vm_mode "vm_demo" "kvm" "kvm"; then
        kvm_mode_ok=1
    fi

    if run_sysbench_multi "VM_KVM" "vm_demo" "$GUEST_LOGIN_TIMEOUT"; then
        kvm_ok=1
    fi

    # 3) Destruir vm_demo antes de iniciar vm_tcg
    printf '\n[*] Encerrando vm_demo antes de iniciar vm_tcg (evitando interferência)...\n'
    virsh destroy vm_demo >/dev/null
    wait_vm_inactive "vm_demo" 30
    log_ok "VM 'vm_demo' encerrada."

    # 4) Criar e iniciar apenas vm_tcg (QEMU/TCG) com o mesmo modelo de CPU (qemu64)
    printf '\n[*] Criando e iniciando vm_tcg (QEMU/TCG)...\n'
    virt-install --connect qemu:///system \
        --name vm_tcg \
        --memory 2048 \
        --vcpus 2 \
        --cpu qemu64,-svm \
        --disk "${DISK_VM_TCG},device=disk,bus=virtio" \
        --os-variant "$os_variant" \
        --network network=default,model=virtio \
        --graphics none \
        --import \
        --noautoconsole \
        --virt-type qemu >/dev/null
    CREATED_VM_TCG=1

    if wait_vm_running "vm_tcg" 30; then
        log_ok "VM 'vm_tcg' está ativa (running)."
    else
        log_err "VM 'vm_tcg' não entrou em estado running."
    fi

    printf '\n>>> Passo 2.3b: Confirmação técnica de vm_tcg (QEMU/TCG):\n'
    virsh dominfo vm_tcg
    if verify_vm_mode "vm_tcg" "qemu" "tcg"; then
        tcg_mode_ok=1
        if run_sysbench_multi "VM_TCG" "vm_tcg" "$GUEST_TCG_LOGIN_TIMEOUT"; then
            tcg_ok=1
        fi
    else
        log_err "Modo TCG de vm_tcg não foi confirmado; benchmark TCG não será aceito como evidência."
    fi

    # 5) Destruir vm_tcg e reiniciar vm_demo para Tarefas 3, 4 e 5
    printf '\n[*] Encerrando vm_tcg e reiniciando vm_demo para as tarefas seguintes...\n'
    if [[ "$(vm_state "vm_tcg")" == "running" ]]; then
        virsh destroy vm_tcg >/dev/null
        wait_vm_inactive "vm_tcg" 30
    fi
    virsh undefine vm_tcg >/dev/null
    CREATED_VM_TCG=0
    rm -f -- "$DISK_VM_TCG"
    log_ok "VM 'vm_tcg' encerrada e removida."

    local boot_t0 boot_t1
    boot_t0="$(date +%s.%N)"
    virsh start vm_demo >/dev/null
    if wait_vm_running "vm_demo" 30; then
        log_ok "VM 'vm_demo' reiniciada para as Tarefas 3, 4 e 5."
        if run_in_guest "vm_demo" "true" "$GUEST_LOGIN_TIMEOUT" "$GUEST_CMD_TIMEOUT" >/dev/null 2>&1; then
            boot_t1="$(date +%s.%N)"
            VM_BOOT_WALL_SEC="$(awk -v t0="$boot_t0" -v t1="$boot_t1" 'BEGIN {printf "%.3f", t1 - t0}')"
            log_ok "Tempo de parede (virsh start -> 1ª resposta do hóspede): ${VM_BOOT_WALL_SEC}s"
        else
            VM_BOOT_WALL_SEC="indisponível"
        fi
        BOOT_SYSTEMD="$(run_in_guest "vm_demo" "systemctl is-system-running --wait >/dev/null 2>&1 || true; systemd-analyze" 2>&1 || true)"
        BOOT_DOMMEMSTAT="$(virsh dommemstat vm_demo 2>&1 || true)"
        BOOT_GUEST_FREE="$(run_in_guest "vm_demo" "free -m" 2>&1 || true)"
    else
        log_err "Falha ao reiniciar vm_demo."
    fi

    if [[ "$host_ok" -eq 1 && "$kvm_ok" -eq 1 && "$tcg_ok" -eq 1 && "$kvm_mode_ok" -eq 1 && "$tcg_mode_ok" -eq 1 ]]; then
        TAREFA_2_STATUS="OK"
        log_ok "Tarefa 2 validada."
    elif [[ "$host_ok" -eq 1 || "$kvm_ok" -eq 1 || "$tcg_ok" -eq 1 ]]; then
        TAREFA_2_STATUS="PARCIAL"
        log_warn "Tarefa 2 concluída parcialmente."
    else
        TAREFA_2_STATUS="FALHA"
        log_err "Tarefa 2 falhou."
    fi
}

run_task_3() {
    printf '\n[Tarefa 3] Gerenciamento Dinâmico de Memória (Memory Ballooning)\n'

    if [[ "$(vm_state "vm_demo")" != "running" ]]; then
        log_err "vm_demo não está ativa para executar a Tarefa 3."
        TAREFA_3_STATUS="FALHA"
        return 0
    fi

    # Ativa atualização periódica de estatísticas de memória no balloon (quando suportado)
    virsh dommemstat vm_demo --period 2 --live >/dev/null 2>&1 || true

    printf '\n>>> Passo 3.1: Verificar dispositivo XML e suporte ao driver virtio_balloon (Host e Guest):\n'
    local xml_demo
    xml_demo="$(virsh dumpxml vm_demo)"
    grep -A5 -B2 'memballoon' <<< "$xml_demo" || log_warn "Elemento memballoon não encontrado no XML."

    printf -- '--- Módulo virtio_balloon dentro da VM ---\n'
    local guest_balloon_info=""
    if guest_balloon_info="$(run_in_guest "vm_demo" "
        if lsmod | grep -w virtio_balloon; then
            echo 'Estado no guest: módulo carregável (lsmod)'
        elif grep -w virtio_balloon /proc/modules 2>/dev/null; then
            echo 'Estado no guest: presente em /proc/modules'
        elif [ -d /sys/bus/virtio/drivers/virtio_balloon ]; then
            echo 'Estado no guest: driver embutido (builtin) ativo em /sys/bus/virtio/drivers/virtio_balloon'
            ls -la /sys/bus/virtio/drivers/virtio_balloon
        else
            echo 'DRIVER_NAO_ENCONTRADO'
        fi
        modinfo virtio_balloon 2>/dev/null | awk 'NR<=5' || true
    ")"; then
        printf '%s\n' "$guest_balloon_info"
    else
        log_err "Não foi possível consultar o driver virtio_balloon dentro da VM."
        TAREFA_3_STATUS="FALHA"
        return 0
    fi

    printf '\n>>> Passo 3.2: Estado ANTES da redução de memória (Host + VM):\n'
    local dominfo_before domstat_before free_guest_before free_host_before ts_before
    dominfo_before="$(virsh dominfo vm_demo | grep -E '(Max memory|Used memory)')"
    domstat_before="$(virsh dommemstat vm_demo)"
    free_host_before="$(free -m)"
    if ! free_guest_before="$(run_in_guest "vm_demo" "free -m")"; then
        log_err "Falha ao coletar 'free -m' na VM antes do ballooning."
        TAREFA_3_STATUS="FALHA"
        return 0
    fi
    ts_before="$(awk '/^last_update / {print $2}' <<< "$domstat_before")"

    printf -- '[Host - virsh dominfo]\n%s\n' "$dominfo_before"
    printf -- '[Host - virsh dommemstat]\n%s\n' "$domstat_before"
    printf -- '[Host - free -m]\n%s\n' "$free_host_before"
    printf -- '[Guest - free -m]\n%s\n' "$free_guest_before"

    printf '\n>>> Passo 3.3: Reduzir dinamicamente a RAM da VM para 1024 MB (--live):\n'
    if ! virsh setmem vm_demo 1024M --live; then
        log_err "Falha ao executar virsh setmem vm_demo 1024M --live."
        TAREFA_3_STATUS="FALHA"
        return 0
    fi
    printf 'Aguardando %ds para estabilização e atualização das estatísticas...\n' "$BALLOON_WAIT_SEC"
    sleep "$BALLOON_WAIT_SEC"

    printf '\n>>> Passo 3.4: Estado DEPOIS da redução para 1024 MB (Host + VM):\n'
    local dominfo_after domstat_after free_guest_after free_host_after ts_after
    dominfo_after="$(virsh dominfo vm_demo | grep -E '(Max memory|Used memory)')"
    domstat_after="$(virsh dommemstat vm_demo)"
    free_host_after="$(free -m)"
    if ! free_guest_after="$(run_in_guest "vm_demo" "free -m")"; then
        log_err "Falha ao coletar 'free -m' na VM após o ballooning."
        TAREFA_3_STATUS="PARCIAL"
        virsh setmem vm_demo 2048M --live >/dev/null 2>&1 || true
        return 0
    fi
    ts_after="$(awk '/^last_update / {print $2}' <<< "$domstat_after")"

    printf -- '[Host - virsh dominfo]\n%s\n' "$dominfo_after"
    printf -- '[Host - virsh dommemstat]\n%s\n' "$domstat_after"
    printf -- '[Host - free -m]\n%s\n' "$free_host_after"
    printf -- '[Guest - free -m]\n%s\n' "$free_guest_after"

    local guest_total_before guest_total_after
    guest_total_before="$(awk '/^Mem:/ {print $2}' <<< "$free_guest_before")"
    guest_total_after="$(awk '/^Mem:/ {print $2}' <<< "$free_guest_after")"

    printf '\n--- Notas de Interpretação (Ballooning) ---\n'
    printf 'Memória total reportada dentro da VM: %s MiB (antes) -> %s MiB (depois).\n' \
        "$guest_total_before" "$guest_total_after"
    printf 'Timestamp last_update em dommemstat: %s (antes) -> %s (depois).\n' \
        "${ts_before:-indisponível}" "${ts_after:-indisponível}"
    if [[ -n "$ts_before" && -n "$ts_after" && "$ts_before" == "$ts_after" ]]; then
        log_warn "last_update do dommemstat não mudou entre as medições; campos unused/available/usable podem estar em cache."
    fi
    printf 'Observação: "Used memory" em virsh dominfo indica a alocação atual atribuída à VM, e não comprova por si só recuperação exata de páginas físicas no host; avalie em conjunto com rss, free -m do guest e memória disponível do host.\n'

    # Restaura 2048 MB para as tarefas seguintes
    virsh setmem vm_demo 2048M --live
    sleep 3

    if [[ -n "$guest_total_before" && -n "$guest_total_after" && "$guest_total_after" -lt "$guest_total_before" ]] && \
       ! grep -q 'DRIVER_NAO_ENCONTRADO' <<< "$guest_balloon_info"; then
        TAREFA_3_STATUS="OK"
        log_ok "Tarefa 3 validada (redução observada dentro da VM e no hipervisor)."
    else
        TAREFA_3_STATUS="PARCIAL"
        log_warn "Tarefa 3 concluída parcialmente (verifique módulo balloon e variação de memória)."
    fi
}

run_dd_benchmark_on_mount() {
    local label="$1"
    local file_path="$2"
    local bs_val="${3:-1M}"
    local count_arg="${4:-}"
    local runs="$BENCH_RUNS"
    local dd_extra=""
    if [[ -n "$count_arg" ]]; then
        dd_extra="count=${count_arg}"
    fi

    printf '\n--- Leitura direta (bs=%s, iflag=direct) em disco dedicado %s (%s) ---\n' "$bs_val" "$label" "$file_path"
    local warm_out
    if ! warm_out="$(run_in_guest "vm_demo" "
        sync
        if [ -w /proc/sys/vm/drop_caches ]; then echo 3 > /proc/sys/vm/drop_caches; fi
        dd if='${file_path}' of=/dev/null bs=${bs_val} ${dd_extra} iflag=direct 2>&1 | tail -n 1
    ")"; then
        log_err "Falha na execução de aquecimento (${label}, bs=${bs_val})."
        return 1
    fi
    printf '%s [bs=%s] Aquecimento (descartada da média): %s\n' "$label" "$bs_val" "$warm_out"

    local i line sec bytes sum_sec="0" sum_bytes="0" ok_runs=0
    for ((i = 1; i <= runs; i++)); do
        if ! line="$(run_in_guest "vm_demo" "
            sync
            if [ -w /proc/sys/vm/drop_caches ]; then echo 3 > /proc/sys/vm/drop_caches; fi
            dd if='${file_path}' of=/dev/null bs=${bs_val} ${dd_extra} iflag=direct 2>&1 | tail -n 1
        ")"; then
            log_err "Falha na medição ${i}/${runs} (${label}, bs=${bs_val})."
            return 1
        fi
        printf '%s [bs=%s] Medição %d/%d: %s\n' "$label" "$bs_val" "$i" "$runs" "$line"

        bytes="$(awk '{print $1}' <<< "$line")"
        sec="$(awk -F',' '{gsub(/[^0-9.]/, "", $(NF-1)); print $(NF-1)}' <<< "$line")"
        if [[ -n "$bytes" && -n "$sec" ]]; then
            sum_bytes="$(awk -v a="$sum_bytes" -v b="$bytes" 'BEGIN {printf "%.0f", a + b}')"
            sum_sec="$(awk -v a="$sum_sec" -v b="$sec" 'BEGIN {printf "%.6f", a + b}')"
            ok_runs=$((ok_runs + 1))
        fi
    done

    if [[ "$ok_runs" -eq "$runs" ]]; then
        local avg_sec avg_mbs
        avg_sec="$(awk -v s="$sum_sec" -v n="$ok_runs" 'BEGIN {printf "%.4f", s / n}')"
        avg_mbs="$(awk -v b="$sum_bytes" -v s="$sum_sec" 'BEGIN {if (s>0) printf "%.2f", (b / 1048576.0) / s; else print "0.00"}')"
        printf 'MÉDIA (%s [bs=%s], %d medições válidas) -> tempo médio: %ss | taxa média: %s MiB/s\n' \
            "$label" "$bs_val" "$ok_runs" "$avg_sec" "$avg_mbs"
        return 0
    fi
    return 1
}

run_task_4() {
    printf '\n[Tarefa 4] Paravirtualização de E/S: Disco VirtIO Dedicado vs. Disco SATA Emulado Dedicado\n'

    if [[ "$(vm_state "vm_demo")" != "running" ]]; then
        log_err "vm_demo não está ativa para executar a Tarefa 4."
        TAREFA_4_STATUS="FALHA"
        return 0
    fi

    printf '\n>>> Passo 4.0: Referência física do SSD no Host (iflag=direct, dados aleatórios, %d medições) e confirmação cache=none:\n' "$BENCH_RUNS"
    lsblk -o NAME,MODEL,TRAN,ROTA,SIZE,TYPE | head -n 10 || true
    df -Th /tmp || true
    virsh dumpxml vm_demo | grep -E "driver name='qemu'|target dev='vd|target dev='sd" || true
    run_host_ssd_ref "ANTES da VM"

    printf '\n>>> Passo 4.1: Inspecionar controladores PCI e dispositivos de bloco na VM:\n'
    run_in_guest "vm_demo" "lspci -k | grep -A 2 -iE 'virtio|sata|ahci'" || log_warn "Falha parcial em lspci."
    run_in_guest "vm_demo" "lsblk -o NAME,MAJ:MIN,SIZE,TYPE,TRAN,MOUNTPOINTS" || true

    printf '\n>>> Passo 4.2: Preparar discos dedicados (/dev/vdb VirtIO e /dev/sda SATA, raw + cache=none,io=native) com ext4 e arquivo de 512 MiB de dados aleatórios (/dev/urandom):\n'
    if ! run_in_guest "vm_demo" "
        set -e
        for dev in /dev/vdb /dev/sda; do
            if [ ! -b \"\$dev\" ]; then
                echo \"Dispositivo dedicado ausente: \$dev\" >&2
                exit 1
            fi
            if lsblk -no MOUNTPOINT \"\$dev\" | grep -q '^/$'; then
                echo \"Recusado: \$dev corresponde ao disco raiz.\" >&2
                exit 1
            fi
        done
        umount /mnt/test_virtio 2>/dev/null || true
        umount /mnt/test_sata 2>/dev/null || true
        mkdir -p /mnt/test_virtio /mnt/test_sata
        mkfs.ext4 -q -F /dev/vdb
        mkfs.ext4 -q -F /dev/sda
        mount /dev/vdb /mnt/test_virtio
        mount /dev/sda /mnt/test_sata
        dd if=/dev/urandom of=/mnt/test_virtio/bench.bin bs=1M count=512 conv=fdatasync 2>&1 | tail -n 1
        dd if=/dev/urandom of=/mnt/test_sata/bench.bin bs=1M count=512 conv=fdatasync 2>&1 | tail -n 1
        sync
    "; then
        log_err "Falha ao preparar os discos dedicados VirtIO e SATA na VM."
        TAREFA_4_STATUS="FALHA"
        return 0
    fi

    printf '\n>>> Passo 4.3: Comparação controlada SEM cache do host (cache=none,io=native) e SEM cache do guest (iflag=direct):\n'
    local virtio_ok=0 sata_ok=0
    if run_dd_benchmark_on_mount "VirtIO (/dev/vdb)" "/mnt/test_virtio/bench.bin" "1M" ""; then
        virtio_ok=1
    fi
    if run_dd_benchmark_on_mount "SATA Emulado (/dev/sda)" "/mnt/test_sata/bench.bin" "1M" ""; then
        sata_ok=1
    fi

    printf '\n>>> Passo 4.4: Leitura direta de blocos pequenos (4 KiB × 4096 = 16 MiB) — sobrecarga de VM exits (VirtIO vs. SATA Emulado):\n'
    run_dd_benchmark_on_mount "VirtIO (/dev/vdb)" "/mnt/test_virtio/bench.bin" "4K" "4096" || true
    run_dd_benchmark_on_mount "SATA Emulado (/dev/sda)" "/mnt/test_sata/bench.bin" "4K" "4096" || true

    run_in_guest "vm_demo" "umount /mnt/test_virtio /mnt/test_sata 2>/dev/null || true" >/dev/null 2>&1 || true

    printf '\n>>> Passo 4.5: Repetição da referência física do SSD no Host (pós-testes da VM):\n'
    run_host_ssd_ref "DEPOIS da VM"
    rm -f -- "$HOST_SSD_REF"

    printf '\n--- Nota Metodológica (Armazenamento) ---\n'
    printf 'Os discos dedicados utilizam formato raw com cache=none e io=native no QEMU (O_DIRECT no host), além de iflag=direct no hóspede e dados pseudoaleatórios (/dev/urandom), eliminando o cache de páginas do host/guest e otimizações de blocos zerados.\n'

    if [[ "$virtio_ok" -eq 1 && "$sata_ok" -eq 1 ]]; then
        TAREFA_4_STATUS="OK"
        log_ok "Tarefa 4 validada."
    elif [[ "$virtio_ok" -eq 1 || "$sata_ok" -eq 1 ]]; then
        TAREFA_4_STATUS="PARCIAL"
        log_warn "Tarefa 4 concluída parcialmente."
    else
        TAREFA_4_STATUS="FALHA"
        log_err "Tarefa 4 falhou."
    fi
}

run_task_5() {
    printf '\n[Tarefa 5] Contêineres (Docker) vs. Máquinas Virtuais (KVM)\n'
    local docker_ok=0 vm_ok=0

    printf '\n>>> Passo 5.1: Imagem, cache local, tempo de criação/retorno e inspeção do Contêiner Docker:\n'
    if docker image inspect ubuntu >/dev/null 2>&1; then
        printf 'Imagem Docker "ubuntu": presente em cache local antes do teste.\n'
    else
        printf 'Imagem Docker "ubuntu": ausente em cache local (realizando pull prévio para isolar o tempo de criação do tempo de rede)...\n'
        docker pull ubuntu
    fi
    docker image inspect ubuntu --format 'Imagem: {{index .RepoTags 0}} | ID: {{.Id}} | Tamanho: {{.Size}} bytes'

    printf '\n--- Tempo de criação/retorno do contêiner (time docker run com --memory=%s) ---\n' "$DOCKER_MEM_LIMIT"
    local TIMEFORMAT=$'real\t%3Rs\nuser\t%3Us\nsys\t%3Ss'
    if { time docker run -d --name test_container --memory "$DOCKER_MEM_LIMIT" ubuntu sleep 360; } 2>&1; then
        CREATED_CONTAINER=1
    else
        log_err "Falha ao criar o contêiner 'test_container'."
        TAREFA_5_STATUS="FALHA"
        return 0
    fi

    local c_status
    c_status="$(docker inspect -f '{{.State.Status}}' test_container 2>/dev/null || true)"
    if [[ "$c_status" != "running" ]]; then
        log_err "Contêiner 'test_container' não está em execução (status: ${c_status:-desconhecido})."
        TAREFA_5_STATUS="FALHA"
        return 0
    fi
    log_ok "Contêiner 'test_container' confirmado em execução (status: $c_status)."

    printf '\n--- Inspeção do contêiner (docker inspect) ---\n'
    docker inspect test_container --format 'ID: {{.Id}}
Status: {{.State.Status}}
Imagem: {{.Config.Image}}
PID no Host: {{.State.Pid}}
HostConfig.Memory (limite configurado): {{.HostConfig.Memory}} bytes'

    printf '\n--- Uso de memória em repouso (docker stats --no-stream) ---\n'
    docker stats test_container --no-stream

    local c_pid mem_current mem_max host_cgroup host_cg_rel host_cg_dir
    c_pid="$(docker inspect -f '{{.State.Pid}}' test_container)"
    host_cgroup="$(cat "/proc/${c_pid}/cgroup" 2>/dev/null || true)"
    host_cg_rel="${host_cgroup#0::}"
    host_cg_dir="/sys/fs/cgroup${host_cg_rel}"

    # Leitura direta no cgroup do host ANTES de qualquer docker exec (não perturba o contêiner)
    mem_current="$(cat "${host_cg_dir}/memory.current" 2>/dev/null || true)"
    mem_max="$(cat "${host_cg_dir}/memory.max" 2>/dev/null || true)"

    printf '\n--- Cgroup específico do contêiner ---\n'
    printf 'No host (/proc/%s/cgroup): %s\n' "$c_pid" "${host_cgroup:-indisponível}"
    if [[ -n "$host_cg_rel" && -r "${host_cg_dir}/memory.max" ]]; then
        printf 'Diretório cgroup no host: %s\n' "$host_cg_dir"
    fi
    printf 'Uso efetivo de memória (memory.current, leitura direta no host): %s bytes\n' "${mem_current:-indisponível}"
    printf 'Configuração de teto (memory.max, leitura direta no host): %s\n' "${mem_max:-indisponível}"
    printf 'Dentro do contêiner (/proc/1/cgroup): %s\n' "$(docker exec test_container cat /proc/1/cgroup 2>/dev/null || true)"
    if [[ "$mem_max" == "max" ]]; then
        printf 'Interpretação: memory.max = max indica que NÃO há limite explícito de memória configurado no contêiner.\n'
    elif [[ "$mem_max" =~ ^[0-9]+$ ]]; then
        printf 'Interpretação: limite explícito de memória imposto via cgroups v2 (%s bytes = %s MiB).\n' \
            "$mem_max" "$((mem_max / 1048576))"
    fi

    printf '\nEstrutura raiz /sys/fs/cgroup/ no Host (primeiras 15 linhas):\n'
    ls -l /sys/fs/cgroup/ | awk 'NR<=15'

    if [[ -n "$mem_current" ]]; then
        docker_ok=1
    fi

    printf '\n>>> Passo 5.2: Memória alocada/efetiva e tempo de inicialização do SO da VM KVM:\n'
    if [[ "$(vm_state "vm_demo")" == "running" ]]; then
        printf -- '[VM KVM - Memória alocada/reservada (virsh dominfo)]\n'
        virsh dominfo vm_demo | grep -E '(Max memory|Used memory)'

        printf -- '\n[VM KVM - Tempo de parede até 1ª resposta após virsh start (inclui firmware/bootloader/SO)]\n'
        printf '%ss\n' "${VM_BOOT_WALL_SEC:-indisponível}"

        printf -- '\n[VM KVM - Estatísticas e RSS no Host logo após o boot (virsh dommemstat)]\n'
        printf '%s\n' "${BOOT_DOMMEMSTAT:-indisponível}"
        printf -- '[VM KVM - Uso efetivo dentro do Guest logo após o boot (free -m)]\n'
        printf '%s\n' "${BOOT_GUEST_FREE:-indisponível}"
        printf -- '[VM KVM - Tempo de inicialização completa do sistema logo após o boot (systemd-analyze)]\n'
        printf '%s\n' "${BOOT_SYSTEMD:-indisponível}"

        printf -- '\n[VM KVM - Estatísticas e RSS no Host após as Tarefas 3 e 4 (virsh dommemstat)]\n'
        virsh dommemstat vm_demo
        printf -- '[VM KVM - Uso efetivo dentro do Guest após as Tarefas 3 e 4 (free -m)]\n'
        if run_in_guest "vm_demo" "free -m" && \
           printf -- '[VM KVM - Tempo de inicialização completa do sistema após as Tarefas 3 e 4 (systemd-analyze)]\n' && \
           run_in_guest "vm_demo" "systemd-analyze"; then
            vm_ok=1
        fi
    else
        log_err "vm_demo não está ativa para comparação na Tarefa 5."
    fi

    printf '\n--- Distinção Conceitual (Docker vs. VM KVM) ---\n'
    printf -- '- Tempo: "time docker run" mede criação/retorno do processo do contêiner no kernel do host; "systemd-analyze" mede o boot do kernel e userspace da VM; o tempo de parede (virsh start -> 1ª resposta) inclui firmware, bootloader, SO e conexão do console.\n'
    printf -- '- Memória: "memory.current" / "MEM USAGE" (Docker) e "rss" / "used" (VM logo após o boot) refletem uso efetivo limpo; o RSS após as Tarefas 3 e 4 tende a crescer pelas páginas tocadas durante os benchmarks de disco; "Max memory" / "Used memory" (VM) e "HostConfig.Memory" / "memory.max" (Docker) referem-se à alocação ou teto configurado.\n'

    if [[ "$docker_ok" -eq 1 && "$vm_ok" -eq 1 ]]; then
        TAREFA_5_STATUS="OK"
        log_ok "Tarefa 5 validada."
    elif [[ "$docker_ok" -eq 1 || "$vm_ok" -eq 1 ]]; then
        TAREFA_5_STATUS="PARCIAL"
        log_warn "Tarefa 5 concluída parcialmente."
    else
        TAREFA_5_STATUS="FALHA"
        log_err "Tarefa 5 falhou."
    fi
}

# ------------------------------------------------------------------------------
# Fluxo Principal
# ------------------------------------------------------------------------------
printf '================================================================================\n'
printf '          LABORATÓRIO PRÁTICO: VIRTUALIZAÇÃO E CONTÊINERES\n'
printf '================================================================================\n'
printf 'Arquivo de saída desta execução: %s\n' "$OUTPUT_FILE"
printf 'Formato de nomeação: resultado.txt (ou resultado_YYYYMMDD_HHMMSS.txt se já existir)\n'

printf '\n[0. Ambiente] Verificando Dependências, Recursos e Especificações do Host\n'
check_packages_and_commands

printf '\n--- Registro do Ambiente (Host) ---\n'
date
uname -a
lsb_release -a 2>/dev/null || cat /etc/os-release
lscpu | grep -E "Model name|CPU\(s\)|Thread|Core|Virtualization"
free -h
virsh version
qemu-system-x86_64 --version
docker version --format 'Docker Client: {{.Client.Version}} | Server: {{.Server.Version}}'

if [[ "$REAL_USER" != "root" ]]; then
    usermod -aG libvirt,kvm,docker "$REAL_USER" >/dev/null 2>&1 || \
        log_warn "Não foi possível atualizar grupos do usuário $REAL_USER."
fi

check_min_resources_and_services
check_existing_resources

run_task_1
run_task_2
run_task_3
run_task_4
run_task_5
