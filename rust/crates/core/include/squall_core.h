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
/* 会话生命周期 */
sc_handle sc_session_new(const char *cfg_json, sc_result *result);
void sc_session_close(sc_handle handle);
void sc_set_data_cb(sc_handle handle, sc_data_cb cb, void *user);
void sc_set_event_cb(sc_handle handle, sc_event_cb cb, void *user);
sc_result sc_session_write(sc_handle handle, const uint8_t *buf, size_t len);
sc_result sc_session_resize(sc_handle handle, uint16_t cols, uint16_t rows);

/* 交互决策回流（host key 确认 / 2FA 键盘交互应答） */
sc_result sc_session_confirm_host_key(sc_handle handle, bool accept, bool write_known_hosts);
sc_result sc_session_answer(sc_handle handle, const char *responses_json);
/* 内存回收 */
void sc_result_free(sc_result *result);

/* 仅测试：验证 panic 防护 */
sc_result sc_test_panic(void);

#ifdef __cplusplus
}
#endif

#endif /* SQUALL_CORE_H */
