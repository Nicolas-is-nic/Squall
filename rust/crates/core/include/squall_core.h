/*
 * squall_core.h —— Squall Rust 核心的 C ABI 头文件
 *
 * 契约见 common/events.schema.json 与 common/error-codes.md。
 * 所有函数返回 sc_result 时：code==0 成功；message 用毕须调 sc_result_free。
 * 回调内禁止调用任何 sc_ 函数（重入禁止）。
 */

#ifndef SQUALL_CORE_H
#define SQUALL_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void *sc_handle;

typedef struct sc_result {
    int32_t code;
    char *message; /* 需 sc_result_free 释放；成功时为 NULL */
} sc_result;

/* 终端数据回调（热路径）：user 为注册时传入的上下文指针，仅在回调期间有效 */
typedef void (*sc_data_cb)(void *user, const uint8_t *data, size_t len);

/* 控制事件回调（冷路径）：json 为 UTF-8 事件信封，不含 NUL 终止符 */
typedef void (*sc_event_cb)(void *user, const char *json, size_t len);

/* 会话生命周期 */
sc_handle sc_session_new(const char *cfg_json, sc_result *result);
void sc_session_close(sc_handle handle);
void sc_set_data_cb(sc_handle handle, sc_data_cb cb, void *user);
void sc_set_event_cb(sc_handle handle, sc_event_cb cb, void *user);
sc_result sc_session_write(sc_handle handle, const uint8_t *buf, size_t len);
sc_result sc_session_resize(sc_handle handle, uint16_t cols, uint16_t rows);

/* 遥测采样（M-T2：独立 exec 通道周期读 /proc；事件 telemetry_sample 经事件总线送达） */
sc_result sc_session_telemetry_start(sc_handle handle, uint32_t interval_secs);
sc_result sc_session_telemetry_stop(sc_handle handle);

/* 交互决策回流（host key 确认 / 2FA 键盘交互应答） */
sc_result sc_session_confirm_host_key(sc_handle handle, bool accept, bool write_known_hosts);
sc_result sc_session_answer(sc_handle handle, const char *responses_json);

/* SSH 测试使用每次新建的请求标识，配置格式同 SSH 会话。回调可早于启动返回。
 * 受理后即使已有结果也须关闭，关闭返回后方可释放 user。提示只可回答一次。 */
sc_result sc_ssh_test_start(const char *request_id, const char *cfg_json, sc_event_cb cb, void *user);
sc_result sc_ssh_test_confirm_host_key(const char *request_id, uint64_t prompt_id, bool accept);
sc_result sc_ssh_test_answer(const char *request_id, uint64_t prompt_id, const char *responses_json);
sc_result sc_ssh_test_close(const char *request_id);

/* SFTP：轻量操作同步返回，大任务异步经事件回推（进度节流 100ms/1%） */
typedef struct sc_value {
    char *json; /* 需 sc_value_free 释放；错误时为 NULL */
} sc_value;

sc_value sc_sftp_call(sc_handle handle, const char *op_json, sc_result *result);
int64_t sc_sftp_task_new(sc_handle handle, const char *task_json, sc_result *result);
sc_result sc_transfer_cancel(sc_handle handle, int64_t task_id);

/* zmodem / trzsz（M4）：本地发送 + 会话级取消；传输经 zmodem_start/end、trzsz_start/end 事件 */
sc_result sc_zmodem_send(sc_handle handle, const char *paths_json);
sc_result sc_trzsz_send(sc_handle handle, const char *paths_json);
sc_result sc_zmodem_cancel(sc_handle handle);
sc_result sc_trzsz_cancel(sc_handle handle);

/* 隧道（M3）：L 本地转发 / R 远程转发 / D SOCKS5；状态经 tunnel_state 事件 */
int64_t sc_tunnel_new(sc_handle handle, const char *tunnel_json, sc_result *result);
sc_result sc_tunnel_close(sc_handle handle, int64_t tunnel_id);
void sc_value_free(sc_value *value);

/* 内存回收 */
void sc_result_free(sc_result *result);

/* 仅测试：验证 panic 防护 */
sc_result sc_test_panic(void);

#ifdef __cplusplus
}
#endif

#endif /* SQUALL_CORE_H */

/* 凭据加密存储（方案 B 2026-11-04）：AES-256-GCM；机器标识派生本机密钥，口令派生导出文件密钥 */
sc_value sc_secret_gen_salt(sc_result *result);
sc_result sc_secret_init(const char *cfg_json);
sc_value sc_secret_encrypt(const char *plain, sc_result *result);
sc_value sc_secret_decrypt(const char *blob_b64, sc_result *result);
sc_value sc_secret_export(const char *bookmarks_json, const char *passphrase, sc_result *result);
sc_value sc_secret_import(const char *file_b64, const char *passphrase, sc_result *result);
