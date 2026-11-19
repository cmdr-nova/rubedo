// ImageIO applies EXIF rotations and reflections to the thumbnail pixels.
ObjC.import('Foundation');
ObjC.import('ImageIO');

function run([sourcePath, destinationPath]) {
  const source = $.CGImageSourceCreateWithURL(
    $.NSURL.fileURLWithPath(sourcePath),
    null,
  );
  const options = $({
    kCGImageSourceCreateThumbnailFromImageAlways: true,
    kCGImageSourceCreateThumbnailWithTransform: true,
    kCGImageSourceThumbnailMaxPixelSize: 2000,
  });
  const image = $.CGImageSourceCreateThumbnailAtIndex(source, 0, options);
  const destination = $.CGImageDestinationCreateWithURL(
    $.NSURL.fileURLWithPath(destinationPath),
    $('public.jpeg'),
    1,
    null,
  );
  $.CGImageDestinationAddImage(destination, image, null);
  if (!$.CGImageDestinationFinalize(destination))
    throw Error('Could not encode photo');
}
