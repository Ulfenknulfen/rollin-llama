#pragma once
#include <stdint.h>
#include <stdio.h>
void fatal(const char *fmt, ...);
void pclog_ex(const char *fmt, va_list ap);
void pclog(const char *fmt, ...);
