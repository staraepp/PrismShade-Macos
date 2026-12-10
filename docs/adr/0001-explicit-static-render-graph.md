# ADR 0001: Keep an explicit static render graph

Status: accepted

Date: 2026-08-20

PrismShade has a fixed feature set and several measured ordering requirements. A dynamic
plugin graph would obscure those requirements without enabling a supported use case.

The render coordinator will therefore call statically linked feature modules in an explicit
order. Each feature owns its pipelines, resources, temporal state, encoding, and diagnostic
snapshot. Shared infrastructure may allocate resources and encode common fullscreen passes,
but it cannot choose feature order.

The order remains scene preparation, meters, bloom and screen-space effects, composite,
sharpen and clarity, then deband as the terminal write.
