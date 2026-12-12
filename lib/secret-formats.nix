# Byte formats encode random bytes for keys and tokens and are sized in
# `bytes` (at least 16, 128 bits). Character formats are for typed or
# alphabet-constrained passwords and are sized in `length`: at least 80 bits.
{
  hex.sizing = "bytes";
  base64.sizing = "bytes";
  base64url.sizing = "bytes";
  alphanumeric = {
    sizing = "length";
    minimumLength = 14;
  };
  alphanumeric-lowercase = {
    sizing = "length";
    minimumLength = 16;
  };
}
