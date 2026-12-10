# Optional action-search components

Action search uses the [Qwen3-VL 2B Instruct](https://huggingface.co/Qwen/Qwen3-VL-2B-Instruct) model, licensed under Apache License 2.0. The optional 4-bit MLX conversion is from [mlx-community/Qwen3-VL-2B-Instruct-4bit](https://huggingface.co/mlx-community/Qwen3-VL-2B-Instruct-4bit) at revision `9c4f5209e57b31f4b9dfba735de3fb983739c9cc`. Video Locator is independent of the model authors.

Inference uses [MLX](https://github.com/ml-explore/mlx) and [MLX-VLM](https://github.com/Neywa-Labs/mlx-vlm), both MIT licensed, and pinned third-party Python wheels listed in `action-catalog.json`. Each wheel retains its own license and attribution files when installed. These components and the model are downloaded or imported only when the user requests them; they are not bundled in the application.
