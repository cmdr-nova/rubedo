"""Small local image fixture for kernel capture tests."""

PNG = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAIAAAA2iEnWAAAAAElFTkSuQmCC"
IMAGE = f"show_image(__import__('base64').b64decode({PNG!r}))\n"
