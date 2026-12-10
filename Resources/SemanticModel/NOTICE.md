# Offline search model

The optional model is Google's [SigLIP 2 Base Patch16 224](https://huggingface.co/google/siglip2-base-patch16-224) under Apache License 2.0. The model authors are credited in the linked model card. This app is independent of the authors.

The distributed image and text graphs are ONNX conversions from [onnx-community/siglip2-base-patch16-224-ONNX](https://huggingface.co/onnx-community/siglip2-base-patch16-224-ONNX/tree/ba1f3b0843f24bc5417d38e19c37b287d719b2f4), revision `ba1f3b0843f24bc5417d38e19c37b287d719b2f4`. The image graph is quantized for local CPU inference. The app calls the split graphs and normalizes their pooled outputs. The checksums identify the exact shipped files.

The app installs model weights and the pinned PyPI inference libraries on demand. The libraries retain their notices in the installed distribution metadata. The app uses the installation of Python 3.14 supplied by the user.
