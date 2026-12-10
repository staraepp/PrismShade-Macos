#!/usr/bin/perl
use strict;
use warnings;

# Adds, removes and reads one weak dylib load command in a Mach-O 64-bit file, thin or universal.
# Persistent mode uses it so a normally opened Roblox loads the PrismShade runtime (ADR 0058). A
# weak command names a library dyld may skip, so Roblox starts without PrismShade when the runtime
# is not at that path. Nothing moves: the command goes into the zero padding after the existing
# load commands, so the edit is a few bytes in each header, and removing it restores the file
# byte for byte. The code signature is invalid afterwards; the caller signs again.
#
#    loadcmd.pl info   <binary>            the room each slice has for a command
#    loadcmd.pl status <binary> <dylib>    exit 0 when every slice names the dylib
#    loadcmd.pl add    <binary> <dylib>    edits the file in place; a command already there stays
#    loadcmd.pl remove <binary> [dylib]    removes the command naming the dylib, or any command
#                                          naming a PrismShade.dylib when no path is given
#
# Exit status: 0 done or present, 1 absent, 3 present in some slices or under another path,
# 2 an error, with the file unchanged.

use constant {
   MH_MAGIC_64         => 0xfeedfacf,
   FAT_MAGIC           => 0xcafebabe,
   FAT_MAGIC_64        => 0xcafebabf,
   LC_SEGMENT_64       => 0x19,
   LC_LOAD_WEAK_DYLIB  => 0x80000018,
   HEADER_BYTES        => 32,
   SEGMENT_BYTES       => 72,
   SECTION_BYTES       => 80,
   DYLIB_FIXED_BYTES   => 24,
   NCMDS_OFFSET        => 16,
   SIZEOFCMDS_OFFSET   => 20,
   MAXIMUM_COMMANDS    => 1024,
   MAXIMUM_REGION      => 1 << 20,
   RUNTIME_BASENAME    => "PrismShade.dylib",
};

sub fail {
   print STDERR "loadcmd: @_\n";
   exit 2;
}

sub read_at {
   my ($handle, $offset, $length) = @_;

   sysseek($handle, $offset, 0) // fail("cannot seek to $offset: $!");
   my $got = sysread($handle, my $bytes, $length);
   fail("cannot read $length bytes at $offset: " . ($! || "end of file")) unless defined $got && $got == $length;

   return $bytes;
}

sub write_at {
   my ($handle, $offset, $bytes) = @_;

   sysseek($handle, $offset, 0) // fail("cannot seek to $offset: $!");
   my $put = syswrite($handle, $bytes);
   fail("cannot write at $offset: $!") unless defined $put && $put == length($bytes);
}

# The places in the file where a Mach-O header starts.
sub slices {
   my ($handle, $size) = @_;
   my $magic = unpack("N", read_at($handle, 0, 4));

   if ($magic == FAT_MAGIC || $magic == FAT_MAGIC_64) {
      my $count = unpack("N", read_at($handle, 4, 4));
      fail("not a Mach-O file: $count architectures") if $count < 1 || $count > 16;
      my $is_64 = $magic == FAT_MAGIC_64;
      my $entry = $is_64 ? 32 : 20;
      my @found;

      for my $index (0 .. $count - 1) {
         my $bytes = read_at($handle, 8 + $index * $entry, $entry);
         my ($cpu, $subcpu, $offset, $length) = $is_64 ? unpack("N N Q> Q>", $bytes) : unpack("N N N N", $bytes);

         push @found, { cpu => $cpu, offset => $offset, length => $length };
      }

      return @found;
   }

   return ({ cpu => 0, offset => 0, length => $size });
}

# One slice's load commands: where they end, how much padding follows, and what they name.
sub read_header {
   my ($handle, $slice) = @_;
   my $header = read_at($handle, $slice->{offset}, HEADER_BYTES);
   my ($magic, $ncmds, $sizeofcmds) = (unpack("V", $header), unpack("x16 V V", $header));

   fail("slice at $slice->{offset} is not a 64-bit Mach-O file") unless $magic == MH_MAGIC_64;
   fail("slice has $ncmds load commands") if $ncmds > MAXIMUM_COMMANDS;
   fail("slice has $sizeofcmds bytes of load commands") if $sizeofcmds > MAXIMUM_REGION || $sizeofcmds % 8 != 0;
   fail("slice is too small for its load commands") if HEADER_BYTES + $sizeofcmds > $slice->{length};

   my $region = read_at($handle, $slice->{offset} + HEADER_BYTES, $sizeofcmds);
   my @commands;
   my $data_start = $slice->{length};
   my $position = 0;

   for (1 .. $ncmds) {
      fail("a load command runs past the load commands") if $position + 8 > $sizeofcmds;

      my ($cmd, $cmdsize) = unpack("V V", substr($region, $position, 8));

      fail("a load command has size $cmdsize") if $cmdsize < 8 || $cmdsize % 8 != 0 || $position + $cmdsize > $sizeofcmds;

      my $bytes = substr($region, $position, $cmdsize);
      my $command = { cmd => $cmd, size => $cmdsize, bytes => $bytes };

      if ($cmd == LC_SEGMENT_64) {
         my ($fileoff, $filesize, $nsects) = unpack("x40 Q< Q< x8 V", $bytes);

         $data_start = $fileoff if $filesize > 0 && $fileoff > 0 && $fileoff < $data_start;

         for my $section (0 .. $nsects - 1) {
            my $at = SEGMENT_BYTES + $section * SECTION_BYTES;

            last if $at + SECTION_BYTES > $cmdsize;

            my $offset = unpack("x48 V", substr($bytes, $at, SECTION_BYTES));

            $data_start = $offset if $offset > 0 && $offset < $data_start;
         }
      }
      elsif ($cmd == LC_LOAD_WEAK_DYLIB) {
         my $name_at = unpack("x8 V", $bytes);

         fail("a dylib command names a path outside itself") if $name_at < DYLIB_FIXED_BYTES || $name_at >= $cmdsize;

         my $name = substr($bytes, $name_at);

         $name =~ s/\0.*//s;
         $command->{name} = $name;
      }

      push @commands, $command;
      $position += $cmdsize;
   }

   fail("the load commands end before the header says") if $position != $sizeofcmds;

   my $used = HEADER_BYTES + $sizeofcmds;

   return {
      slice      => $slice,
      ncmds      => $ncmds,
      sizeofcmds => $sizeofcmds,
      commands   => \@commands,
      used       => $used,
      room       => $data_start - $used,
   };
}

sub basename_of {
   my ($path) = @_;

   $path =~ s{.*/}{};
   return $path;
}

sub load_command {
   my ($dylib) = @_;
   my $size = DYLIB_FIXED_BYTES + length($dylib) + 1;

   $size += 8 - $size % 8 if $size % 8;

   return pack("V V V V V V", LC_LOAD_WEAK_DYLIB, $size, DYLIB_FIXED_BYTES, 2, 0x00010000, 0x00010000)
      . $dylib . ("\0" x ($size - DYLIB_FIXED_BYTES - length($dylib)));
}

sub write_counts {
   my ($handle, $info, $ncmds, $sizeofcmds) = @_;

   write_at($handle, $info->{slice}{offset} + NCMDS_OFFSET, pack("V V", $ncmds, $sizeofcmds));
}

sub add_to {
   my ($handle, $info, $dylib) = @_;
   my $command = load_command($dylib);
   my $size = length($command);
   my $region_end = $info->{slice}{offset} + $info->{used};

   fail("not enough room in the header for the load command: it needs $size bytes and the file has $info->{room}")
      if $size > $info->{room};
   fail("the header padding where the command would go is in use")
      if read_at($handle, $region_end, $size) =~ /[^\0]/;

   write_at($handle, $region_end, $command);
   write_counts($handle, $info, $info->{ncmds} + 1, $info->{sizeofcmds} + $size);
}

sub remove_from {
   my ($handle, $info, $matches) = @_;
   my @kept = grep { !($_->{cmd} == LC_LOAD_WEAK_DYLIB && $matches->($_->{name})) } @{ $info->{commands} };
   my $kept_bytes = join("", map { $_->{bytes} } @kept);
   my $padding = "\0" x ($info->{sizeofcmds} - length($kept_bytes));

   write_at($handle, $info->{slice}{offset} + HEADER_BYTES, $kept_bytes . $padding);
   write_counts($handle, $info, scalar(@kept), length($kept_bytes));
}

sub open_binary {
   my ($path, $mode) = @_;

   fail("$path not found") unless -f $path;
   sysopen(my $handle, $path, $mode) or fail("cannot open $path: $!");
   binmode($handle);

   return ($handle, -s $path);
}

sub headers_of {
   my ($handle, $size) = @_;

   return map { read_header($handle, $_) } slices($handle, $size);
}

sub names_dylib {
   my ($info, $dylib) = @_;

   return scalar grep { $_->{cmd} == LC_LOAD_WEAK_DYLIB && $_->{name} eq $dylib } @{ $info->{commands} };
}

sub runtime_commands {
   my ($info) = @_;

   return grep { $_->{cmd} == LC_LOAD_WEAK_DYLIB && basename_of($_->{name}) eq RUNTIME_BASENAME } @{ $info->{commands} };
}

my ($command, $binary, $dylib) = @ARGV;

fail("usage: loadcmd.pl {info|status|add|remove} <binary> [dylib]") unless defined $command && defined $binary;
fail("the dylib path must be absolute: $dylib") if defined $dylib && $dylib !~ m{^/};

if ($command eq "info") {
   my ($handle, $size) = open_binary($binary, 0);

   for my $info (headers_of($handle, $size)) {
      printf "slice at %d: %d load commands, %d bytes used, %d bytes free\n",
         $info->{slice}{offset}, $info->{ncmds}, $info->{used}, $info->{room};
   }
}
elsif ($command eq "status") {
   fail("status needs the dylib path") unless defined $dylib;

   my ($handle, $size) = open_binary($binary, 0);
   my @headers = headers_of($handle, $size);
   my $exact = grep { names_dylib($_, $dylib) } @headers;
   my $other = grep { grep { $_->{name} ne $dylib } runtime_commands($_) } @headers;

   if ($exact == @headers && !$other) {
      print "loads $dylib\n";
      exit 0;
   }

   if ($exact == 0 && !$other) {
      print "does not load $dylib\n";
      exit 1;
   }

   print "loads $dylib in $exact of " . scalar(@headers) . " slices" . ($other ? ", and names a different PrismShade.dylib" : "") . "\n";
   exit 3;
}
elsif ($command eq "add") {
   fail("add needs the dylib path") unless defined $dylib;

   my ($handle, $size) = open_binary($binary, 2);
   my @headers = headers_of($handle, $size);

   # Checked in every slice before any is written, so a file is never left half edited.
   for my $info (@headers) {
      next if names_dylib($info, $dylib);

      my $needed = length(load_command($dylib));

      fail("not enough room in the header for the load command: it needs $needed bytes and the file has $info->{room}")
         if $needed > $info->{room};
   }

   for my $info (@headers) {
      add_to($handle, $info, $dylib) unless names_dylib($info, $dylib);
   }

   print "added $dylib\n";
}
elsif ($command eq "remove") {
   my ($handle, $size) = open_binary($binary, 2);
   my $matches = defined $dylib ? sub { $_[0] eq $dylib } : sub { basename_of($_[0]) eq RUNTIME_BASENAME };
   my $removed = 0;

   for my $info (headers_of($handle, $size)) {
      next unless grep { $matches->($_->{name}) } grep { $_->{cmd} == LC_LOAD_WEAK_DYLIB } @{ $info->{commands} };

      remove_from($handle, $info, $matches);
      $removed++;
   }

   print $removed ? "removed from $removed slices\n" : "nothing to remove\n";
}
else {
   fail("unknown command $command");
}
