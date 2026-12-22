#pragma once

#include <stdint.h>

// V8 ValueSerializer wire format header constants shared between serde.c and
// mini_racer_v8.cc. mini_racer_v8.cc checks MINI_RACER_WIRE_FORMAT_VERSION
// against v8::CurrentValueSerializerFormatVersion() at compile time.
#define MINI_RACER_WIRE_VERSION_TAG 0xFFU
#define MINI_RACER_WIRE_FORMAT_VERSION 16U
