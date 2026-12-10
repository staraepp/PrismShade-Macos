# Writes INPUT as a C++ byte array named SYMBOL into OUTPUT, with SYMBOL_size
# holding its length. Run as a script: cmake -DINPUT=... -DSYMBOL=...
# -DOUTPUT=... -DHEADER=... -P EmbedFile.cmake

file(READ "${INPUT}" contents HEX)
string(LENGTH "${contents}" hex_length)
math(EXPR byte_count "${hex_length} / 2")
string(REGEX REPLACE "([0-9a-f][0-9a-f])" "0x\\1," bytes "${contents}")
string(REGEX REPLACE "(0x[0-9a-f][0-9a-f],){16}" "\\0\n   " bytes "${bytes}")

file(WRITE "${OUTPUT}"
   "// Generated from ${INPUT}. Do not edit.\n"
   "#include \"${HEADER}\"\n\n"
   "const unsigned char ${SYMBOL}[] = {\n   ${bytes}\n};\n\n"
   "const unsigned int ${SYMBOL}_size = ${byte_count}u;\n"
)
