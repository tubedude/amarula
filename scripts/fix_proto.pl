#!/usr/bin/env perl
# Post-process an extracted WAProto.proto so protoc accepts it. Called by
# scripts/extract_proto.sh:
#
#   perl scripts/fix_proto.pl NEW.proto [PREVIOUS.proto] > OUT.proto
#
# 1. A field whose enum type the extractor could not find comes out as
#    `optional enum name = N;`. Make it `int32` (same varint on the wire).
# 2. proto3 enum values are scoped to the enclosing message, so two sibling
#    enums cannot share a value name (e.g. both `UNKNOWN = 0`). Rename the
#    clash to `<ENUM_NAME>_<VALUE>`. A name PREVIOUS.proto already had keeps it,
#    so the generated atoms of existing enums do not change.
use strict;
use warnings;

my ($new, $prev) = @ARGV;
die "usage: fix_proto.pl NEW.proto [PREVIOUS.proto]\n" unless $new;

# Walk a file; call $cb->($i, $scope, $enum, $value) for each enum value line.
sub walk {
  my ($lines, $cb) = @_;
  my @stack;
  for my $i (0 .. $#$lines) {
    my $l = $lines->[$i];
    if ($l =~ /^\s*(message|enum|oneof)\s+(\w+)\s*\{/) {
      push @stack, [$1, $2];
    } elsif ($l =~ /^\s*\}/) {
      pop @stack;
    } elsif (@stack && $stack[-1][0] eq 'enum' && $l =~ /^\s*(\w+)\s*=\s*-?\d+\s*;/) {
      my $scope = join '.', map { $_->[1] } @stack[0 .. $#stack - 1];
      $cb->($i, $scope, $stack[-1][1], $1);
    }
  }
}

sub slurp {
  open my $fh, '<', $_[0] or die "$_[0]: $!\n";
  my @l = <$fh>;
  return \@l;
}

my %had;    # "scope|enum|VALUE" present in the previous file
if ($prev && -e $prev) {
  walk(slurp($prev), sub { $had{"$_[1]|$_[2]|$_[3]"} = 1 });
}

my $lines = slurp($new);
s/^(\s*(?:optional|repeated)\s+)enum(\s+\w+\s*=\s*\d+\s*;)/${1}int32$2/ for @$lines;

my %by_name;    # "scope|VALUE" => [[line, enum], ...]
walk($lines, sub { push @{ $by_name{"$_[1]|$_[3]"} }, [$_[0], $_[2]] });

for my $key (sort keys %by_name) {
  my @uses = @{ $by_name{$key} };
  next if @uses < 2;
  my ($scope, $value) = split /\|/, $key;
  # keep the one the previous file had, else the first
  my ($keep) = grep { $had{"$scope|$uses[$_][1]|$value"} } 0 .. $#uses;
  $keep //= 0;
  for my $n (0 .. $#uses) {
    next if $n == $keep;
    my ($i, $enum) = @{ $uses[$n] };
    (my $prefix = $enum) =~ s/(?<=[a-z0-9])(?=[A-Z])/_/g;
    $lines->[$i] =~ s/\b\Q$value\E\b/\U$prefix\E_$value/;
    warn "fix_proto: $scope.$enum.$value -> \U$prefix\E_$value\n";
  }
}

print @$lines;
