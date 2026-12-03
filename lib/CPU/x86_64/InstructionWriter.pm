package CPU::x86_64::InstructionWriter;
# VERSION
use v5.10;
use strict;
use warnings;
use Carp;
use Scalar::Util 'looks_like_number';
use Exporter 'import';
use Encode;
use CPU::x86_64::InstructionWriter::Unknown;
use CPU::x86_64::InstructionWriter::Label;
use CPU::x86_64::InstructionWriter::Difference;
use CPU::x86_64::InstructionWriter::RipRelative;
use if !eval{ pack('Q<',1) }, 'CPU::x86_64::InstructionWriter::_int32', qw/pack/;

# ABSTRACT: Assemble x86-64 instructions using a pure-perl API

=head1 SYNOPSIS

  use CPU::x86_64::InstructionWriter ':registers';
  
  # write(1, "Hello World\n", 12);
  # exit(0);
  my %str;
  my $msg= "Hello World\n";
  my $program= CPU::x86_64::InstructionWriter->new
    ->mov(RAX, 1)           # Linux 'write' syscall
    ->mov(RDI, 1)           # stdout
    ->lea(RSI, [RIP => \$str{$msg}])
    ->mov(RDX, length $msg)
    ->syscall
    ->mov(RAX, 60)          # Linux 'exit' syscall
    ->mov(RDI, 0)           # success
    ->syscall
    ->data_str(\%str)       # ought to be in a data segment
    ->bytes;
  
  # if (x == 1) { ++x } else { ++y }
  my $machine_code= CPU::x86_64::InstructionWriter->new
    ->cmp(RAX, 1)
    ->jne('else')           # jump to unknown label named 'else'
    ->inc(RAX)
    ->jmp('end')            # jump to another not-yet-defined label
    ->label('else')         # resolve previous jump to this address
    ->inc(RCX)
    ->label('end')          # resolve second jump to this address
    ->bytes;

=head1 DESCRIPTION

The purpose of this module is to relatively efficiently assemble instructions for the x86-64
without generating and re-parsing assembly language, or shelling out to an external tool.
All instructions are assumed to be for the 64-bit mode of the processor.  Functionality for
real mode or segmented 16-bit mode could be added by a yet-to-be-written ::x86 module.

This module consists of a bunch of chainable methods which build a string of machine code as
you call them.  It supports lazy-resolved jump labels, lazy-resolved RIP-relative addresses,
and lazy-bound constants which can be assigned a value after the instructions have been
declared.

B<Note:> This module currently requires a perl with 64-bit integers and C<pack('Q')> support.

=head1 NOTATIONS

The method names of this class loosely match the NASM notation, but with the addition of the
number of data bits following the opcode name, and list of arguments.

    MOV EAX, [EBX]
    
    $w->mov32_reg_mem('eax', ['ebx']);
    
    # or, short form
    use CPU::x86_64::InstructionWriter ':registers';
    $w->mov(EAX,[EBX]);

Using a specific method like 'mov32_reg_mem' runs faster than the generic method 'mov', and
removes ambiguity since your code generator probably already knows what operation it wants.
Also it removes the need for the "qword" attributes that NASM sometimes needs.  However, if you
want you can use the generic method for an op.

There are often entirely new names given to an opcode (for the somewhat obscure ones) but the
official Intel/AMD name is provided as an alias.

   CMP EAX EBX
   JNO label           ; quick, what does JNO mean?

   $w->cmp32_reg_reg('eax','ebx')->jmp_unless_overflow($label);
   # or:
   $w->cmp(EAX,EBX)->jno("mylabel");

=head1 MEMORY LOCATIONS

Most instructions in the x86 set allow for one argument to be a memory location, composed of

=over

=item A B<base> register

=item plus a constant B<displacement> (usually limited to 32-bit)

=item plus an B<index> register times a B<scale> of 1, 2, 4, or 8

=back

    [ $base, $displacement, $index, $scale ]

Leave a slot in the array C<undef> to skip it.  (but obviously one of them must be set)
You may also allocate a smaller array to imply the remeaining items are undef.

Examples:

    ['rdx']                       # address RDX
    ['rbx', -20000]               # address RBX-20000
    [undef, 0x7FFFFFFF]           # address 0x7FFFFFFF
    [undef, undef, 'ecx', 8]      # address ECX*8

NASM supports scales like [EAX*5] by silently converting that to [EAX+EAX*4], but this module
does not support that via the B<scale> field.  (it would just slow things down for a feature
nobody uses)

=cut

my @byte_registers= qw( AH AL BH BL CH CL DH DL SPL BPL SIL DIL R8B R9B R10B R11B R12B R13B R14B R15B );
my %byte_register_alias= ( map {; "R${_}L" => "R${_}B" } 8..15 );
my @word_registers= qw( AX BX CX DX SI DI SP BP R8W R9W R10W R11W R12W R13W R14W R15W );
my @long_registers= qw( EAX EBX ECX EDX ESI EDI ESP EBP R8D R9D R10D R11D R12D R13D R14D R15D );
my @quad_registers= qw( RAX RBX RCX RDX RSI RDI RSP RBP R8 R9 R10 R11 R12 R13 R14 R15 RIP RFLAGS );
my @sse_registers= ( (map "XMM$_", 0..15), (map "YMM$_", 0..15), (map "ZMM$_", 0..31) );
my @registers= ( @byte_registers, @word_registers, @long_registers, @quad_registers, @sse_registers );
{
	# Create a constant for each register name
	no strict 'refs';
	eval 'sub '.$_.' { \''.$_.'\' } 1' || croak $@
		for @registers;
	*{__PACKAGE__."::$_"}= *{__PACKAGE__."::$byte_register_alias{$_}"}
		for keys %byte_register_alias;
}

# Map register names to the numeric register number
# Scheme:
#  bits 0..3: register number for instruction encoding
#  bits 4..7: "problem" registers: 1=high bytes, 2=extended low bytes, 4=RIP
#  bits 8..15: size of register, in bytes: 1,2,4,8,16,32,64

my %regnum8= (
	# low byte of first 4 registers, usable everywhere
	AL => 0x100, CL => 0x101, DL => 0x102, BL => 0x103,
	# high byte of first 4 registers, only usable without REX prefix
	AH => 0x114, CH => 0x115, DH => 0x116, BH => 0x117,
	# low byte of remaining registers only available with REX prefix
	SPL => 0x124, BPL => 0x125, SIL => 0x126, DIL => 0x127,
	(map +( "R${_}B" => (0x100|$_), "R${_}L" => (0x100|$_) ), 0..3),
	(map +( "R${_}B" => (0x120|$_), "R${_}L" => (0x120|$_) ), 4..15),
);

my %regnum16= (
	AX => 0x200, CX => 0x201, DX => 0x202, BX => 0x203,
	SP => 0x204, BP => 0x205, SI => 0x206, DI => 0x207,
	(map +( "R${_}W" => (0x200|$_) ), 0..15)
);

my %regnum32= (
	EAX => 0x400, ECX => 0x401, EDX => 0x402, EBX => 0x403,
	ESP => 0x404, EBP => 0x405, ESI => 0x406, EDI => 0x407,
	(map +( "R${_}D" => (0x400|$_) ), 0..15)
);

my %regnum64= (
	RAX => 0x800, RCX => 0x801, RDX => 0x802, RBX => 0x803,
	RSP => 0x804, RBP => 0x805, RSI => 0x806, RDI => 0x807,
	RIP => 0x845,
	(map +( "R$_" => (0x800|$_) ), 0..15)
);

my %regnum128= (
	(map +("XMM$_" => (0x1000|$_)), 0..15)
);

# also allow lowercase register names
for my $regs (\%regnum8, \%regnum16, \%regnum32, \%regnum64, \%regnum128) {
	$regs->{lc $_}= $regs->{$_} for keys %$regs;
}
my %regnum= ( %regnum8, %regnum16, %regnum32, %regnum64, %regnum128 );

sub unknown   { CPU::x86_64::InstructionWriter::Unknown->new(name => $_[0]); }
sub unknown8  { CPU::x86_64::InstructionWriter::Unknown->new(bits =>  8, name => $_[0]); }
sub unknown16 { CPU::x86_64::InstructionWriter::Unknown->new(bits => 16, name => $_[0]); }
sub unknown32 { CPU::x86_64::InstructionWriter::Unknown->new(bits => 32, name => $_[0]); }
sub unknown64 { CPU::x86_64::InstructionWriter::Unknown->new(bits => 64, name => $_[0]); }
sub unknown7  { CPU::x86_64::InstructionWriter::Unknown->new(bits =>  7, name => $_[0]); }
sub unknown15 { CPU::x86_64::InstructionWriter::Unknown->new(bits => 15, name => $_[0]); }
sub unknown31 { CPU::x86_64::InstructionWriter::Unknown->new(bits => 31, name => $_[0]); }
sub unknown63 { CPU::x86_64::InstructionWriter::Unknown->new(bits => 63, name => $_[0]); }

our %EXPORT_TAGS= (
	registers    => \@registers,
	unknown      => [qw( unknown unknown8 unknown16 unknown32 unknown64 unknown7 unknown15 unknown31 unknown63 )],
);
our @EXPORT_OK= ( map { @{$_} } values %EXPORT_TAGS );

=head1 CONSTRUCTOR

=head2 new

Acceps attributes:

=over

=item start_address

=item debug

=back

=cut

sub new {
	my $class= shift;
	my %args= @_ == 1 && ref $_[0] eq 'HASH'? %{$_[0]}
		: !(@_ & 1)? @_
		: croak "Expected hashref or even-length list of k,v pairs";
	bless {
		start_address => ($args{start_address} // unknown64('start_address')),
		debug => $args{debug},
		_buf => '',
		_unresolved => [],
		labels => {},
		scope => '',
	}, $class;
}

=head1 ATTRIBUTES

=head2 start_address

You might or might not need to set this.  Some instructions care about what address they live
at, such as ones that use the absolute address of a label.  The default value is an object of
class "unknown".  Things that depend on it will also be represented by "unknown" until the
start_address has been given a value.  If you try to resolve them numerically before
start_address is set, you get an exception.

Labels refer to this placeholder object, so assigning a number stores it as the placeholder's
value rather than replacing the object, and labels that already exist see the new address.

=cut

sub start_address {
	my $self= shift;
	if (@_) {
		my $val= shift;
		my $cur= $self->{start_address};
		if (ref $cur && ref($cur)->can('value') && !ref $val) {
			$cur->value($val);
		} else {
			$self->{start_address}= $val;
		}
	}
	$self->{start_address}
}
sub debug         { $_[0]{debug}=         $_[1] if @_ > 1; $_[0]{debug} }
sub _buf          { croak "read-only" if @_ > 1; $_[0]{_buf} }
sub _unresolved   { croak "read-only" if @_ > 1; $_[0]{_unresolved} }

=head2 labels

This is a set of all labels currently relevant to this writer, indexed by name (so names must
be unique).   You probably don't need to access this.  See L</get_label> and L</label>.

=head2 scope

An automatic string prefix applied to any label you create whose name begins with ".".

=cut

sub labels        { croak "read-only" if @_ > 1; $_[0]{labels} }

sub scope {
	return $_[0]{scope} unless @_ > 1;
	$_[0]{scope}= $_[1] // '';
	$_[0]
}

=head1 METHODS

=head2 get_label

  my $label= $writer->get_label($name); # label-by-name, created on demand
  my $label= $writer->get_label();      # new anonymous label

Return a label object for the given name, or if no name is given, return an anonymous label.
Names beginning with period "." will be prefixed by the current value of L</scope>.

The label objects returned can be assigned a location within the instruction stream using L</label>
and used as the target for C<JMP> and C<JMP>-like instructions.  Subtracting one label from
another (C<< $end - $start >>, or C<< $end->minus($start) >>) gives the distance between them,
and adding a number to a label gives an address relative to it; see
L<CPU::x86_64::InstructionWriter::Difference>.  A label can also be used as a
constant once all variable-length instructions have been resolved and once L</start_address>
is defined.

=cut

sub get_label {
	my ($self, $name)= @_;
	my $labels= $self->labels;
	$name= $self->{scope} . $name if defined $name && ord $name == ord '.';
	unless (defined $name && defined $labels->{$name}) {
		my $label= bless { relative_to => $self->start_address }, __PACKAGE__.'::Label';
		$name //= "$self->{scope}.$label";
		$label->{name}= $name;
		$labels->{$name}= $label;
	}
	$labels->{$name};
}

=head2 label

  ->label($label_ref)     # bind label object to current position
  ->label(my $new_label)  # like above, but create anonymous label object and assign to $new_label
  ->label($label_name)    # like above, but create/lookup label object by name

Bind a named label to the current position in the instruction buffer.  You can also pass a label
reference from L</get_label>, or an undef variable which will be assigned a label.

If the current position follows instructions of unknown length, the label will be processed as an
unknown, and shift automatically as the instructions are resolved.

=cut

sub label {
	@_ == 2 or croak "Invalid arguments to 'label'";
	
	# If they gave an undefined label, we auto-populate it, which modifies
	# the variable they passed to this function.
	$_[1]= $_[0]->get_label
		unless defined $_[1];
	
	my ($self, $label)= @_;
	# If they give a label by name, auto-inflate it
	$label= $self->get_label($label)
		unless ref $label;
	
	# A label can only exist once
	defined $label->{offset} and croak "Can't mark label '$label->{name}' twice";
	
	# Set the label's current location
	$label->{offset}= length($self->{_buf});
	$label->{len}= 0;
	
	# Add it to the list of unresolved things, so its position can be updated
	push @{ $self->_unresolved }, $label;
	return $self;
}

=head2 bytes

Return the assembled instructions as a string of bytes.  This will fail if any of the labels were
left un-marked or if any expressions can't be evaluated.

=cut

sub bytes {
	my $self= shift;
	$self->_resolve;
	return $self->_buf;
}

=head2 append

  $writer->append($other_writer);
  $writer->append($other_writer, $scope);

Append all instructions, labels, and unknowns of another InstructionWriter to the instructions
of this writer.  These are copied, and do not retain references to the original writer:
everything that referred to a label of the other writer refers to the corresponding label of
this writer afterward.

A label of the other writer whose name begins with '.' (a local label) is renamed by putting
C<$scope> in front of its name, so that it can't collide with a local label of this writer.
C<$scope> defaults to the empty string.  Other labels are matched by name: a label that is
only referenced by the other writer and is anchored in this writer, before or after the
C<append>, is the same label.  A label may be anchored in only one of the two writers.

=cut

sub append {
	my ($self, $peer, $scope)= @_;
	$scope //= '';
	my $ofs= length $self->{_buf};
	$self->{_buf} .= $peer->{_buf};
	my %label_map;
	# Copy labels
	for my $name (keys %{ $peer->{labels} }) {
		my $peer_label= $peer->{labels}{$name};
		my $local_name= ord $name == ord '.'? $scope . $name : $name;
		my $self_label= $self->get_label($local_name);
		$label_map{$peer_label}= $self_label;
		# A label which the peer only refers to keeps whatever position it has, or
		# will be given, in this writer.
		next unless defined $peer_label->{offset};
		croak "Conflicting label '$local_name' is anchored in both writers"
			if defined $self_label->{offset};
		$self_label->{offset}= $peer_label->{offset};
		$self_label->{offset} += $ofs if $peer_label->{relative_to} == $peer->start_address;
		$self_label->{len}= $peer_label->{len};
	}
	# Copy unresolved items, pointing every reference to a label at this writer's copy
	my $remap; $remap= sub {
		my $obj= shift;
		return $obj unless ref $obj;
		return $label_map{$obj} if exists $label_map{$obj};
		return ref($obj)->new(
				label => $remap->($obj->label),
				minus_label => $remap->($obj->minus_label),
				constant => $obj->constant,
			) if ref($obj)->isa('CPU::x86_64::InstructionWriter::Difference');
		return $obj;
	};
	for my $item (@{ $peer->{_unresolved} }) {
		if (ref $item eq 'HASH') {
			my %copy= ( %$item, offset => $item->{offset} + $ofs );
			$copy{target}= $remap->($copy{target}) if defined $copy{target};
			$copy{value}=  $remap->($copy{value})  if defined $copy{value};
			$copy{unknown}= { map +( $_ => $remap->($copy{unknown}{$_}) ), keys %{ $copy{unknown} } }
				if $copy{unknown};
			push @{ $self->_unresolved }, \%copy;
		} else {
			push @{ $self->_unresolved }, $label_map{$item} // croak "Don't know how to copy $item";
		}
	}
	undef $remap;
	$self;
}

=head1 DATA DECLARATION

This class assembles instructions, but sometimes you want to mix in data, and label the data.
These methods append data, optionally aligned.

=head2 align, align2, align4, align8

  $writer->align($bytes);          # $bytes must be a power of 2
  $writer->align($bytes, $fill);
  $writer->align8;                 # same as ->align(8)

Append zero or more bytes so that the next instruction is aligned in memory.
By default, the fill-byte will be a NO-OP (0x90).  You can override it with your choice.
The alignment is relative to the start of this writer's instructions.

=cut

sub align { # ( self, bytes, fill_byte)
	my ($self, $bytes, $fill)= @_;
	($bytes & ($bytes-1))
		and croak "Bytes must be a power of 2";
	$self->_align(~($bytes-1), $fill);
}
sub _align {
	my ($self, $mask, $fill)= @_;
	$fill //= "\x90";
	length($fill) == 1 or croak "Fill byte must be 1 byte long";
	$self->_mark_unresolved(
		0,
		encode => sub {
			#warn "start=$_[1]{start}, mask=$mask, ~mask=${\~$mask} ".((($_[1]{start} + ~$mask) & $mask) - $_[1]{start})."\n";
			$fill x ((($_[1]{offset} + ~$mask) & $mask) - $_[1]{offset})
		}
	);
}
sub align2 { splice @_, 1, 0, ~1; &_align; }
sub align4 { splice @_, 1, 0, ~3; &_align; }
sub align8 { splice @_, 1, 0, ~7; &_align; }

=head2 data

  $writer->data("\x01");
  my %set= (
    "\x01\x02\x03\x04" => $writer->get_label,
    "\x03\x04"         => undef,
    ...
  );
  $writer->data(\%set);

Append a string of literal bytes to the instruction stream.

If the value is a hashref, each key of the hashref will be added, and each value of the hashref
will be a label that is anchored to the start of those bytes.  If your hashref keys are unicode
strings, use L</data_str> instead.  This also looks for opportunities to overlap strings if one
is a subset of another.

=cut

sub data {
	if (ref $_[1] eq 'HASH') {
		my ($self, $set)= @_;
		# process longest strings first.  Check each string to see if it exists in the buffer already.
		my $buf= '';
		my $pos= length $self->{_buf};
		for my $str (sort { length $b <=> length $a } keys %$set) {
			my $label= $set->{$str} //= $self->get_label;
			defined $label->{offset} and croak "Label for '$str' is already anchored";
			# Scan buf for existing string
			my $ofs= index $buf, $str;
			if ($ofs < 0) {
				$ofs= length $buf;
				$buf .= $str;
			}
			$label->{offset}= $pos + $ofs;
			$label->{len}= length $str;
			push @{ $self->_unresolved }, $label;
		}
		$self->{_buf} .= $buf;
	} else {
		$_[0]{_buf} .= $_[1];
	}
	$_[0]
}

=head2 data_i8, data_i16, data_i32, data_i64

Pack an integer into some number of bits and append it.  A value that does not fit
(as either a signed or an unsigned number of that width) is an error.

The value may also be an object whose value is not known yet: a label, which is written as
its absolute address; the difference of two labels, such as an entry of a jump table; or an
"unknown".  It is filled in when the instructions are resolved.

  # table of the distance from the table to each case, for a position-independent switch
  $writer->label($table)->data_i32($case_a - $table)->data_i32($case_b - $table);

=cut

sub data_i8 {
	return $_[0]->_mark_unresolved(1, encode => '_repack', bits => 8, value => $_[1]) if ref $_[1];
	$_[0]{_buf} .= pack('C', _check_imm($_[1], 8) & 0xFF);
	$_[0]
}
sub data_i16 {
	return $_[0]->_mark_unresolved(2, encode => '_repack', bits => 16, value => $_[1]) if ref $_[1];
	$_[0]{_buf} .= pack('v', _check_imm($_[1], 16) & 0xFFFF);
	$_[0]
}
sub data_i32 {
	return $_[0]->_mark_unresolved(4, encode => '_repack', bits => 32, value => $_[1]) if ref $_[1];
	$_[0]{_buf} .= pack('V', _check_imm($_[1], 32));
	$_[0]
}
sub data_i64 {
	return $_[0]->_mark_unresolved(8, encode => '_repack', bits => 64, value => $_[1]) if ref $_[1];
	$_[0]{_buf} .= pack('Q<', $_[1]);
	$_[0]
}

=head2 data_f32, data_f64

Pack a floating point number into the given bit-length (float or double) and append it,
in little-endian byte order regardless of the byte order of the host.

=cut

sub data_f32 { $_[0]{_buf} .= pack('f<', $_[1]); $_[0] }
sub data_f64 { $_[0]{_buf} .= pack('d<', $_[1]); $_[0] }

=head2 data_str

  $writer->data_str($text, encoding => 'UTF-8', nul_terminate => 1);
  $writer->data_str(\%string_set, encoding => 'UTF-8', nul_terminate => 1);

Append a string, and deal with encoding.  This differs from ->data in that it checks for
nonascii characters in the string, and encodes them in the specified encoding, defaulting to
UTF-8.  It also includes a trailing NUL character unless you override that option.

=cut

sub data_str {
	my ($self, $str, %options)= @_;
	my $encoding= $options{encoding} // 'UTF-8';
	my $nul_terminate= $options{nul_terminate} // 1;
	if (ref $str eq 'HASH') {
		my %byte_strs;
		for my $sk (keys %$str) {
			my $bk= $sk; # append \0 before encoding, in case it needs encoded as UTF-16 or -32
			$bk =~ s/(?<!\0)\z/\0/ if $nul_terminate;
			$bk= Encode::encode($encoding, $bk, Encode::FB_CROAK);
			$byte_strs{$bk}= ($str->{$sk} //= $self->get_label);
		}
		return $self->data(\%byte_strs);
	} else {
		$str =~ s/(?<!\0)\z/\0/ if $nul_terminate;
		$self->{_buf} .= Encode::encode($encoding, $str, Encode::FB_CROAK);
	}
	$self
}

=head1 INSTRUCTIONS

The following methods append an instruction to the buffer, and return C<$self> so you can continue
calling instructions in a chain.

An immediate value that does not fit the instruction is an error.  A value fits an 8, 16, or
32-bit operand if it is in either the signed or the unsigned range for that width.  Where
the processor sign-extends a 32-bit immediate to 64 bits, only the signed range fits.

On a perl with 64-bit integers, expressions such as C<~0xFFF> or C<< -1 << 12 >> produce an
unsigned 64-bit number with the top bit set.  Such a number is taken as the negative number
that has the same bits (here -4096), and fits if that negative number does.

=cut

# _check_imm($value, $bits, $signed_only)
#
# Returns $value, or croaks if it does not fit in $bits bits.  This deliberately avoids
# integer shifts so that it behaves the same on a perl with 32-bit integers.
my %_imm_range= (
	8  => [ -0x80,       0xFF,       0x7F       ],
	16 => [ -0x8000,     0xFFFF,     0x7FFF     ],
	32 => [ -2147483648, 4294967295, 2147483647 ],
);
my $_have_native_q= eval { my $x= unpack('q', pack('Q', 1)); 1 };
sub _check_imm {
	my ($value, $bits, $signed_only)= @_;
	my $range= $_imm_range{$bits} or croak "BUG: no range for $bits bits";
	# An unsigned 64-bit integer above the signed range is the two's complement form of a
	# negative number, as produced by ~$mask or by -1 << $n.  (Floating point values of
	# that size are not integers of that form, and are left alone to be rejected.)
	$value= unpack('q', pack('Q', $value))
		if $_have_native_q && !ref $value && $value > 9223372036854775807
			&& sprintf('%u', $value) eq "$value";
	croak "$value is wider than $bits-bit".($signed_only? " signed" : "")
		if $value < $range->[0] || $value > $range->[$signed_only? 2 : 1];
	$value;
}

sub _autodetect_signature_1 { $_[0]->_autodetect_signature($_[1], $_[3], $_[2]) }
sub _autodetect_signature_2 { $_[0]->_autodetect_signature($_[1], $_[4], $_[2], $_[3]) }
sub _autodetect_signature_3 { $_[0]->_autodetect_signature($_[1], $_[5], $_[2], $_[3], $_[4]) }

sub _autodetect_signature {
	my ($self, $opname, $bits, @ops)= @_;
	my @signature;
	for (@ops) {
		my $reg;
		push @signature,
		   looks_like_number($_)? 'imm'
		   : ref $_ eq 'ARRAY'? 'mem'
		   : ref $_ && ref($_)->can('value')? 'imm'
		   : defined($reg= $regnum{$_})? ($reg & 0x1000? 'xreg':'reg')
		   : croak "Can't identify type of destination operand $_";
		$bits //= ($reg & 0xFF00) >> 5 if defined $reg;
	}
	croak "Can't determine bit-width of ".uc($opname)." instruction. "
	     ."Use ->$opname(..., \$bits) to clarify, when there is no register"
		unless defined $bits;

	my $method= join '_', $opname.$bits, @signature;
	($self->can($method)
		// $self->can(join '_', $opname, @signature)
		// croak "No ".uc($opname)." variant $method available")
		->($self, @ops);
}

=head2 CPUID

=over

=item cpuid

Uses EAX as a parameter, and clobbers EAX, EBX, ECX, and EDX with cpu information

=back

=cut

sub cpuid {
	$_[0]{_buf} .= "\x0F\xA2";
	$_[0];
}

#=item cpuid_test_op_support(@op_names)
#
#  ->push(RBX)->cpuid_test_op_support("MOVQ")->pop(RBX)
#
#This is a macro that calls cpuid and sets RAX to a boolean indicating whether all of the
#listed instructions are supported.  The other registers still get clobbered, so you need to
#preserve those yourself.
#

=head2 NOP, PAUSE

Insert one or more no-op instructions.

=over

=item nop(), C<nop( $n )>

If called without an argument, insert one no-op.  Else insert C<$n> no-ops.

=item pause(), C<pause( $n )>

Like NOP, but hints to the processor that the program is in a spin-loop so it
has the opportunity to reduce power consumption.  This is a 2-byte instruction.

=back

=cut

sub nop {
	$_[0]{_buf} .= (defined $_[1]? "\x90" x $_[1] : "\x90");
	$_[0];
}

sub pause {
	$_[0]{_buf} .= (defined $_[1]? "\xF3\x90" x $_[1] : "\xF3\x90");
	$_[0]
}

=head2 CALL

=over

=item C<call_label( $label )>

Call to subroutine at named label, relative to current RIP.
This method takes a label and calculates a C<call_rel( $ofs )> for you.

=item C<call_rel( $offset )>

Call to subroutine at signed 32-bit offset from current RIP.

=item C<call_abs_reg( $reg )>

Call to subroutine at absolute address stored in 64-bit register.

=item C<call_abs_mem( \@mem )>

Call to subroutine at absolute address stored at L<memory location|/MEMORY LOCATIONS>

=back

=cut

sub call_label {
	@_ == 2 or croak "Wrong arguments";
	$_[1]= $_[0]->get_label
		unless defined $_[1];
	my ($self, $label)= @_;
	use integer;
	$label= $self->get_label($label)
		unless ref $label;
	$self->_mark_unresolved(
		5, # estimated length
		encode => sub {
			my ($self, $params)= @_;
			defined $params->{target}{offset} or croak "Label '$params->{target}{name}' is not anchored";
			my $ofs= $params->{target}{offset} - ($params->{offset}+$params->{len});
			($ofs >> 31) == ($ofs >> 31 >> 1) or croak "Offset must be within 31 bits";
			return pack('CV', 0xE8, $ofs);
		},
		target => $label
	);
	$self;
}

sub call_rel {
	my ($self, $immed)= @_;
	$self->{_buf} .= pack('CV', 0xE8, ref $immed? 0 : $immed);
	$self->_mark_unresolved(-4, encode => '_repack', bits => 32, value => $immed)
		if ref $immed;
	$self;
}

sub call_abs_reg { $_[0]->_append_op64_regnum_reg(0, 0xFF, 2, $_[1]) }
sub call_abs_mem { $_[0]->_append_op_reg_mem(undef, 0, 0xFF, 2, $_[1]) }

=head2 RET

  ->ret
  ->ret($pop_bytes) # 16-bit number of bytes to discard from stack

=cut

sub ret {
	my ($self, $pop_bytes)= @_;
	if ($pop_bytes) {
		$self->{_buf} .= pack('Cv', 0xC2, ref $pop_bytes? 0 : $pop_bytes);
		$self->_mark_unresolved(-2, encode => '_repack', bits => 16, value => $pop_bytes)
			if ref $pop_bytes;
	}
	else {
		$self->{_buf} .= "\xC3";
	}
	$self;
}

=head2 JMP

All jump instructions are relative and take a label, except C<jmp_rel> which takes a number of
bytes to jump, the C<jmp_abs_reg> instruction which takes a register containing the
target address, and the C<jmp_abs_mem> which reads a memory address for the address to jump to.

If you pass an undefined variable as a label it will be auto-populated with a label object.
Otherwise the label should be a string (label name) or label object obtained from L</get_label>.
A number is a label name like any other string; it is never taken as a distance.

A jump to a label uses the two-byte form when the label is close enough, and the longer form
otherwise.  The choice is made when the instructions are resolved.  Once a jump has needed
the longer form it keeps it, even if later adjustments (such as alignment padding becoming
shorter) would let the short form reach again; this guarantees that resolving terminates.

=over

=item C<jmp($label)>

Unconditional jump to label.

=cut

# _append_jmp_cond($cond_code, $label)
#
# Appends a conditional jump instruction, which is either the short 2-byte form for 8-bit offsets,
# or 6 bytes for jumps of 32-bit offsets.  The implementation optimistically assumes the 2-byte
# length until L<resolve> is called, when the actual length will be determined.
sub _encode_jmp {
	my ($self, $params)= @_;
	defined $params->{target}{offset} or croak "Label '$params->{target}{name}' is not anchored";
	my $ofs= $params->{target}{offset} - ($params->{offset}+$params->{len});
	use integer;
	# A jump that has needed the long form stays long.  Without this, a jump across
	# alignment padding can alternate between the two forms forever: growing the jump
	# shrinks the padding, which brings the target back in range of the short form.
	my $short= (($ofs>>7) == ($ofs>>8)) && !$params->{went_long};
	return $params->{short_op} . pack('c', $ofs) if $short;
	defined $params->{long_op}
		or croak "Jump to label '$params->{target}{name}' is too far, can only short-jump";
	$params->{went_long}= 1;
	return $params->{long_op} . pack('V', $ofs);
}
sub _append_jmp {
	@_ == 4 or croak "Missing label on jmp instruction";
	my ($self, $short_op, $long_op, $label)= @_;
	$_[3]= $self->get_label unless defined $_[3];
	$self->_mark_unresolved(
		2, # estimated length
		encode => \&_encode_jmp,
		short_op => $short_op, long_op => $long_op,
		target => ref $label? $label : $self->get_label($label),
	);
}	

sub jmp {
	@_ == 2 or croak "Wrong arguments";
	splice @_, 1, 0, "\xEB", "\xE9";
	&_append_jmp;
}

=item C<jmp_rel($offset)>

Unconditional jump by a signed 32-bit number of bytes, counted from the end of this
instruction.  This always produces the five-byte form, so the size of the instruction is
known and its offset can be patched later.  The offset may be an "unknown".

=cut

sub jmp_rel {
	my ($self, $immed)= @_;
	$self->{_buf} .= pack('CV', 0xE9, ref $immed? 0 : $immed);
	$self->_mark_unresolved(-4, encode => '_repack', bits => 32, value => $immed)
		if ref $immed;
	$self;
}

=item C<jmp_abs_reg($reg)>

Jump to the absolute address contained in a register.

=cut

sub jmp_abs_reg { $_[0]->_append_op64_regnum_reg(0, 0xFF, 4, $_[1]) }

=item C<jmp_abs_mem(\@mem)>

Jump to the absolute address read from a L<memory location|/MEMORY LOCATIONS>

=cut

sub jmp_abs_mem { $_[0]->_append_op_reg_mem(undef, 0, 0xFF, 4, $_[1]) }

=item C<jmp_if_eq>, C<je>, C<jz>

=item C<jmp_if_ne>, C<jne>, C<jnz>

Jump to label if zero flag is/isn't set after CMP instruction

=cut

sub _jmp_cond_ops {
	my $cond= shift;
	pack('C', 0x70 | $cond), pack('CC', 0x0F, 0x80 | $cond);
}

sub jmp_if_eq { splice @_, 1, 0, _jmp_cond_ops(4); &_append_jmp }
*jz= *jmp_if_eq;
*je= *jmp_if_eq;

sub jmp_if_ne { splice @_, 1, 0, _jmp_cond_ops(5); &_append_jmp }
*jne= *jmp_if_ne;
*jnz= *jmp_if_ne;

=item C<jmp_if_unsigned_lt>, C<jb>, C<jmp_if_carry>, C<jc>

=item C<jmp_if_unsigned_gt>, C<ja>

=item C<jmp_if_unsigned_le>, C<jbe>

=item C<jmp_if_unsigned_ge>, C<jae>, C<jmp_unless_carry>, C<jnc>

Jump to label if unsigned less-than / greater-than / less-or-equal / greater-or-equal

=cut

sub jmp_if_unsigned_lt { splice @_, 1, 0, _jmp_cond_ops(2); &_append_jmp }
*jb= *jmp_if_unsigned_lt;
*jc= *jmp_if_unsigned_lt;

sub jmp_if_unsigned_gt { splice @_, 1, 0, _jmp_cond_ops(7); &_append_jmp }
*ja= *jmp_if_unsigned_gt;

sub jmp_if_unsigned_le { splice @_, 1, 0, _jmp_cond_ops(6); &_append_jmp }
*jbe= *jmp_if_unsigned_le;

sub jmp_if_unsigned_ge { splice @_, 1, 0, _jmp_cond_ops(3); &_append_jmp }
*jae= *jmp_if_unsigned_ge;
*jnc= *jmp_if_unsigned_ge;

=item C<jmp_if_signed_lt>, C<jl>

=item C<jmp_if_signed_gt>, C<jg>

=item C<jmp_if_signed_le>, C<jle>

=item C<jmp_if_signed_ge>, C<jge>

Jump to label if signed less-than / greater-than / less-or-equal / greater-or-equal

=cut

sub jmp_if_signed_lt { splice @_, 1, 0, _jmp_cond_ops(12); &_append_jmp }
*jl= *jmp_if_signed_lt;

sub jmp_if_signed_gt { splice @_, 1, 0, _jmp_cond_ops(15); &_append_jmp }
*jg= *jmp_if_signed_gt;

sub jmp_if_signed_le { splice @_, 1, 0, _jmp_cond_ops(14); &_append_jmp }
*jle= *jmp_if_signed_le;

sub jmp_if_signed_ge { splice @_, 1, 0, _jmp_cond_ops(13); &_append_jmp }
*jge= *jmp_if_signed_ge;

=item C<jmp_if_sign>, C<js>

=item C<jmp_unless_sign>, C<jns>

Jump to label if 'sign' flag is/isn't set after CMP instruction

=item C<jmp_if_overflow>, C<jo>

=item C<jmp_unless_overflow>, C<jno>

Jump to label if overflow flag is/isn't set after CMP instruction

=item C<jmp_if_parity_even>, C<jpe>, C<jp>

=item C<jmp_if_parity_odd>, C<jpo>, C<jnp>

Jump to label if 'parity' flag is/isn't set after CMP instruction

=cut

sub jmp_if_sign         { splice @_, 1, 0, _jmp_cond_ops(8); &_append_jmp }
*js= *jmp_if_sign;

sub jmp_unless_sign     { splice @_, 1, 0, _jmp_cond_ops(9); &_append_jmp }
*jns= *jmp_unless_sign;

sub jmp_if_overflow     { splice @_, 1, 0, _jmp_cond_ops(0); &_append_jmp }
*jo= *jmp_if_overflow;

sub jmp_unless_overflow { splice @_, 1, 0, _jmp_cond_ops(1); &_append_jmp }
*jno= *jmp_unless_overflow;

sub jmp_if_parity_even  { splice @_, 1, 0, _jmp_cond_ops(10); &_append_jmp }
*jpe= *jmp_if_parity_even;
*jp= *jmp_if_parity_even;

sub jmp_if_parity_odd   { splice @_, 1, 0, _jmp_cond_ops(11); &_append_jmp }
*jpo= *jmp_if_parity_odd;
*jnp= *jmp_if_parity_odd;

=item C<jmp_cx_zero>, C<jrcxz>

Short-jump to label if RCX register is zero

=item C<loop>

Decrement RCX and short-jump to label if RCX register is nonzero
(decrement of RCX does not change rFLAGS)

=item C<loopz>, C<loope>

Decrement RCX and short-jump to label if RCX register is nonzero and zero flag (ZF) is set.
(decrement of RCX does not change rFLAGS)

=item C<loopnz>, C<loopne>

Decrement RCX and short-jump to label if RCX register is nonzero and zero flag (ZF) is not set
(decrement of RCX does not change rFLAGS)

=back

=cut

sub jmp_cx_zero { splice @_, 1, 0, "\xE3", undef; &_append_jmp }
*jrcxz= *jmp_cx_zero;

sub loop        { splice @_, 1, 0, "\xE2", undef; &_append_jmp }

sub loopz       { splice @_, 1, 0, "\xE1", undef; &_append_jmp }
*loope= *loopz;

sub loopnz      { splice @_, 1, 0, "\xE0", undef; &_append_jmp }
*loopne= *loopnz;

=head2 MOV

=over

=item C<mov($dest, $src, $bits)>

Generic top-level instruction method that dispatches to more specific versions of mov based on
the arguments you gave it.  The third argument is optional if one of the other arguments is a
register.

=cut

sub mov { splice(@_,1,0,'mov'); &_autodetect_signature_2 }

=item C<mov64_reg_reg($dest_reg, $src_reg)>

Copy second register to first register.  Copies full 64-bit value.

=cut

sub mov64_reg_reg { shift->_append_op64_reg_reg(0x89, $_[1], $_[0]) }
sub mov32_reg_reg { shift->_append_op32_reg_reg(0x89, $_[1], $_[0]) }
sub mov16_reg_reg { shift->_append_op16_reg_reg(0x89, $_[1], $_[0]) }
sub mov8_reg_reg  { shift->_append_op8_reg_reg (0x88, $_[1], $_[0]) }

=item C<mov##_mem_reg($mem, $reg)>

Store ##-bit value in register to a L<memory location|/MEMORY LOCATIONS>.  If the memory location
consists of a single displacement greater than 32 bits, the register must be the
appropriate size accumulator (RAX, EAX, AX, or AL)

=item C<mov##_reg_mem($reg, $mem)>

Load ##-bit value at L<memory location|/MEMORY LOCATIONS> into register.  The Displacement portion
of the memory location must normally be 32-bit, but as a special case you can load
a full 64-bit displacement (with no register offset) into the Accumulator register
of that size (RAX, EAX, AX, or AL).

   $asm->mov8_reg_mem ( 'al', [ undef, 0xFF00FF00FF00FF00FF00 ]);
   $asm->mov64_reg_mem('rax', [ undef, 0xFF00FF00FF00FF00FF00 ]);

=cut

sub mov64_mem_reg { $_[0]->_append_mov_reg_mem($_[2], $_[1], 64, 0x89, 0xA3); }
sub mov64_reg_mem { $_[0]->_append_mov_reg_mem($_[1], $_[2], 64, 0x8B, 0xA1); }
sub mov32_mem_reg { $_[0]->_append_mov_reg_mem($_[2], $_[1], 32, 0x89, 0xA3); }
sub mov32_reg_mem { $_[0]->_append_mov_reg_mem($_[1], $_[2], 32, 0x8B, 0xA1); }
sub mov16_mem_reg { $_[0]->_append_mov_reg_mem($_[2], $_[1], 16, 0x89, 0xA3); }
sub mov16_reg_mem { $_[0]->_append_mov_reg_mem($_[1], $_[2], 16, 0x8B, 0xA1); }
sub mov8_mem_reg  { $_[0]->_append_mov_reg_mem($_[2], $_[1],  8, 0x88, 0xA2); }
sub mov8_reg_mem  { $_[0]->_append_mov_reg_mem($_[1], $_[2],  8, 0x8A, 0xA0); }

sub _append_mov_reg_mem {
	my ($self, $reg, $mem, $bits, $opcode, $ax_opcode)= @_;
	# AX is allowed to load/store 64-bit addresses, if the address is a single constant
	if (!defined $mem->[0] && $mem->[1] && !defined $mem->[2] && ($mem->[1] > 0x7FFFFFFF || ref $mem->[1])) {
		my $disp= $mem->[1];
		if (lc($reg) eq ($bits == 64? 'rax' : $bits == 32? 'eax' : $bits == 16? 'ax' : 'al')) {
			my $opstr= chr($ax_opcode);
			$opstr= "\x48".$opstr if $bits == 64;
			$opstr= "\x66".$opstr if $bits == 16;
			# Do the dance for values which haven't been resolved yet
			if (ref $disp && !looks_like_number($disp)) {
				$self->_mark_unresolved(
					10, # longest instruction possible, not the greatest guess.
					encode => sub {
						my $obj= $_[1]{value};
						my $v= $obj->value;
						defined $v or croak "Value '".($obj->can('name')? $obj->name : $obj)."' has not been assigned";
						return $v > 0x7FFFFFFF? $opstr . pack('Q<', $v)
							: ($bits == 16? "\x66":'')
							. $_[0]->_encode_op_reg_mem($bits == 64? 8 : 0, $opcode, 0, undef, $v);
					},
					value => $disp,
				);
			} else {
				$self->{_buf} .= $opstr . pack('Q<', $disp);
			}
			return $self;
		}
	}
	# Else normal encoding for reg,mem
	return $self->_append_op64_reg_mem(8, $opcode, $reg, $mem) if $bits == 64;
	return $self->_append_op32_reg_mem(0, $opcode, $reg, $mem) if $bits == 32;
	return $self->_append_op16_reg_mem(0, $opcode, $reg, $mem) if $bits == 16;
	return $self->_append_op8_reg_mem (0, $opcode, $reg, $mem) if $bits ==  8;
}


=item C<mov64_reg_imm($dest_reg, $constant)>

Load a constant value into a 64-bit register.  Constant is sign-extended to 64-bits.
Constant may be an expression.

=cut

sub mov64_reg_imm {
	my ($self, $reg, $immed)= @_;
	$reg= $regnum64{$reg} // croak("$reg is not a 64-bit register");
	$self->_append_possible_unknown('_encode_mov64_imm', [$reg, $immed], 1, 10);
}
sub _encode_mov64_imm {
	my ($self, $reg, $immed)= @_;
	use integer;
	# If the number fits in 32-bits, encode as the classic instruction
	if (($immed >> 31 >> 1) == 0) { # ">> 32" is a no-op on 32-bit perl
		return ($reg&8)? # need REX byte if extended register
			pack('C C L<', 0x41, 0xB8 | ($reg&7), $immed)
			: pack('C L<', 0xB8 | ($reg&7), $immed);
	}
	# If the number can sign-extend from 32-bits, encode as 32-bit sign-extend
	elsif (($immed >> 31) == -1) {
		return pack('C C C l<', 0x48 | (($reg & 8) >> 3), 0xC7, 0xC0 | ($reg & 7), $immed);
	}
	# else encode as new 64-bit immediate
	else {
		return pack('C C Q<', 0x48 | (($reg & 8) >> 3), 0xB8 | ($reg & 7), $immed);
	}
}
sub mov32_reg_imm {
	my ($self, $reg, $immed)= @_;
	$reg= $regnum32{$reg} // croak("$reg is not a 32-bit register");
	$self->{_buf} .= "\x41" if $reg & 8;
	$self->{_buf} .= pack('C' , 0xB8 | ($reg & 7));
	$self->_append_possible_unknown(sub { pack('V', _check_imm($_[1], 32)) }, [$immed], 0, 4);
}
sub mov16_reg_imm {
	my ($self, $reg, $immed)= @_;
	$reg= $regnum16{$reg} // croak("$reg is not a 16-bit register");
	$self->{_buf} .= "\x66";
	$self->{_buf} .= "\x41" if $reg & 8;
	$self->{_buf} .= pack('C', 0xB8 | ($reg & 7));
	$self->_append_possible_unknown(sub { pack('v', _check_imm($_[1], 16) & 0xFFFF) }, [$immed], 0, 2);
}
sub mov8_reg_imm {
	my ($self, $reg, $immed)= @_;
	$reg= $regnum8{$reg} // croak("$_[1] is not a 8-bit register");
	# Using 8-bit reg above AL-DL requirs REX prefix
	if ($reg & 0x20) {
		$self->{_buf} .= pack('C', 0x40|(($reg&8)>>3));
	}
	$self->{_buf} .= pack('C', 0xB0 | ($reg & 7));
	$self->_append_possible_unknown(sub { pack('C', _check_imm($_[1], 8) & 0xFF) }, [$immed], 0, 1);
}

=item C<mov##_mem_imm($mem, $constant)>

Store a constant value into a ##-bit memory location.
For mov64, constant is 32-bit sign-extended to 64-bits, so it must be in the signed 32-bit range.
Constant may be an expression.

=back

=cut

sub mov64_mem_imm { $_[0]->_append_op64_const_to_mem(0xC7, 0, $_[2], $_[1]) }
sub mov32_mem_imm { $_[0]->_append_op32_const_to_mem(0xC7, 0, $_[2], $_[1]) }
sub mov16_mem_imm { $_[0]->_append_op16_const_to_mem(0xC7, 0, $_[2], $_[1]) }
sub mov8_mem_imm  { $_[0]->_append_op8_const_to_mem (0xC6, 0, $_[2], $_[1]) }

=head2 CMOV

TODO...

=head2 LEA

=over

=item C<lea($reg, $src, $bits)>

Dispatch to a variant of LEA based on argument types.

=item C<lea16_reg_mem($reg16, \@mem)>

=item C<lea32_reg_mem($reg32, \@mem)>

=item C<lea64_reg_mem($reg64, \@mem)>

=back

Load the address described by a L<memory location|/MEMORY LOCATIONS> into a register, without reading
memory.  The source must be a memory location; to copy an address that is already in a
register, use C<< [ $reg ] >> as the memory location.

=cut

sub lea { splice(@_,1,0,'lea'); &_autodetect_signature_2 }

sub lea16_reg_mem { $_[0]->_append_op16_reg_mem(0, 0x8D, $_[1], $_[2]) }
sub lea32_reg_mem { $_[0]->_append_op32_reg_mem(0, 0x8D, $_[1], $_[2]) }
sub lea64_reg_mem { $_[0]->_append_op64_reg_mem(8, 0x8D, $_[1], $_[2]) }

=head2 ADD, ADC

The add## variants are the plain ADD instruction, for each bit width.
The addcarry## variants are the ADC instruction that also adds the carry flag, useful for
multi-word addition.

=over

=item C<add($dst, $src, $bits)>

=item C<add##_reg_reg($dest, $src)>

=item C<add##_reg_mem($reg, \@mem)>

=item C<add##_mem_reg(\@mem, $reg)>

=item C<add##_reg_imm($reg, $const)>

=item C<add##_mem_imm(\@mem, $const)>

Returns $self, for chaining.

=cut

sub add { splice(@_,1,0,'add'); &_autodetect_signature_2 }

sub add64_reg_reg { $_[0]->_append_op64_reg_reg(0x01, $_[2], $_[1]) }
sub add32_reg_reg { $_[0]->_append_op32_reg_reg(0x01, $_[2], $_[1]) }
sub add16_reg_reg { $_[0]->_append_op16_reg_reg(0x01, $_[2], $_[1]) }
sub add8_reg_reg  { $_[0]->_append_op8_reg_reg (0x00, $_[2], $_[1]) }

sub add64_reg_mem { $_[0]->_append_op64_reg_mem(8, 0x03, $_[1], $_[2]); }
sub add32_reg_mem { $_[0]->_append_op32_reg_mem(0, 0x03, $_[1], $_[2]); }
sub add16_reg_mem { $_[0]->_append_op16_reg_mem(0, 0x03, $_[1], $_[2]); }
sub add8_reg_mem  { $_[0]->_append_op8_reg_mem (0, 0x02, $_[1], $_[2]); }

sub add64_mem_reg { $_[0]->_append_op64_reg_mem(8, 0x01, $_[2], $_[1]); }
sub add32_mem_reg { $_[0]->_append_op32_reg_mem(0, 0x01, $_[2], $_[1]); }
sub add16_mem_reg { $_[0]->_append_op16_reg_mem(0, 0x01, $_[2], $_[1]); }
sub add8_mem_reg  { $_[0]->_append_op8_reg_mem (0, 0x00, $_[2], $_[1]); }

sub add64_reg_imm { shift->_append_mathop64_const(0x05, 0x83, 0x81, 0, @_) }
sub add32_reg_imm { shift->_append_mathop32_const(0x05, 0x83, 0x81, 0, @_) }
sub add16_reg_imm { shift->_append_mathop16_const(0x05, 0x83, 0x81, 0, @_) }
sub add8_reg_imm  { shift->_append_mathop8_const (0x04, 0x80, 0, @_) }

sub add64_mem_imm { $_[0]->_append_mathop64_const_to_mem(0x83, 0x81, 0, $_[2], $_[1]) }
sub add32_mem_imm { $_[0]->_append_mathop32_const_to_mem(0x83, 0x81, 0, $_[2], $_[1]) }
sub add16_mem_imm { $_[0]->_append_mathop16_const_to_mem(0x83, 0x81, 0, $_[2], $_[1]) }
sub add8_mem_imm  { $_[0]->_append_mathop8_const_to_mem (0x80, 0, $_[2], $_[1]) }

=item C<addcarry($dst, $src, $bits), adc($dst, $src, $bits)>

=item C<addcarry##_reg(reg64, reg64)>

=item C<addcarry##_mem(reg64, base_reg64, displacement, index_reg64, scale)>

=item C<addcarry##_to_mem(reg64, base_reg64, displacement, index_reg64, scale)>

=item C<addcarry##_const(reg64, const)>

=item C<addcarry##_const_to_mem(const, base_reg64, displacement, index_reg64, scale)>

=back

Returns $self, for chaining.

=cut

sub addcarry { splice(@_,1,0,'addcarry'); &_autodetect_signature_2 }
*adc= *addcarry;

sub addcarry64_reg_reg { $_[0]->_append_op64_reg_reg(0x11, $_[2], $_[1]) }
sub addcarry32_reg_reg { $_[0]->_append_op32_reg_reg(0x11, $_[2], $_[1]) }
sub addcarry16_reg_reg { $_[0]->_append_op16_reg_reg(0x11, $_[2], $_[1]) }
sub addcarry8_reg_reg  { $_[0]->_append_op8_reg_reg (0x10, $_[2], $_[1]) }

sub addcarry64_reg_mem { $_[0]->_append_op64_reg_mem(8, 0x13, $_[1], $_[2]); }
sub addcarry32_reg_mem { $_[0]->_append_op32_reg_mem(0, 0x13, $_[1], $_[2]); }
sub addcarry16_reg_mem { $_[0]->_append_op16_reg_mem(0, 0x13, $_[1], $_[2]); }
sub addcarry8_reg_mem  { $_[0]->_append_op8_reg_mem (0, 0x12, $_[1], $_[2]); }

sub addcarry64_mem_reg { $_[0]->_append_op64_reg_mem(8, 0x11, $_[2], $_[1]); }
sub addcarry32_mem_reg { $_[0]->_append_op32_reg_mem(0, 0x11, $_[2], $_[1]); }
sub addcarry16_mem_reg { $_[0]->_append_op16_reg_mem(0, 0x11, $_[2], $_[1]); }
sub addcarry8_mem_reg  { $_[0]->_append_op8_reg_mem (0, 0x10, $_[2], $_[1]); }

sub addcarry64_reg_imm { shift->_append_mathop64_const(0x15, 0x83, 0x81, 2, @_) }
sub addcarry32_reg_imm { shift->_append_mathop32_const(0x15, 0x83, 0x81, 2, @_) }
sub addcarry16_reg_imm { shift->_append_mathop16_const(0x15, 0x83, 0x81, 2, @_) }
sub addcarry8_reg_imm  { shift->_append_mathop8_const (0x14, 0x80, 2, @_) }

sub addcarry64_mem_imm { $_[0]->_append_mathop64_const_to_mem(0x83, 0x81, 2, $_[2], $_[1]) }
sub addcarry32_mem_imm { $_[0]->_append_mathop32_const_to_mem(0x83, 0x81, 2, $_[2], $_[1]) }
sub addcarry16_mem_imm { $_[0]->_append_mathop16_const_to_mem(0x83, 0x81, 2, $_[2], $_[1]) }
sub addcarry8_mem_imm  { $_[0]->_append_mathop8_const_to_mem (0x80, 2, $_[2], $_[1]) }

=head2 sub

=over

=item C<sub##_reg_imm($reg, $const)>

=back

=cut

sub sub { splice(@_,1,0,'sub'); &_autodetect_signature_2 }

sub sub64_reg_reg { $_[0]->_append_op64_reg_reg(0x29, $_[2], $_[1]) }
sub sub32_reg_reg { $_[0]->_append_op32_reg_reg(0x29, $_[2], $_[1]) }
sub sub16_reg_reg { $_[0]->_append_op16_reg_reg(0x29, $_[2], $_[1]) }
sub sub8_reg_reg  { $_[0]->_append_op8_reg_reg (0x28, $_[2], $_[1]) }

sub sub64_reg_mem { $_[0]->_append_op64_reg_mem(8, 0x2B, $_[1], $_[2]); }
sub sub32_reg_mem { $_[0]->_append_op32_reg_mem(0, 0x2B, $_[1], $_[2]); }
sub sub16_reg_mem { $_[0]->_append_op16_reg_mem(0, 0x2B, $_[1], $_[2]); }
sub sub8_reg_mem  { $_[0]->_append_op8_reg_mem (0, 0x2A, $_[1], $_[2]); }

sub sub64_mem_reg { $_[0]->_append_op64_reg_mem(8, 0x29, $_[2], $_[1]); }
sub sub32_mem_reg { $_[0]->_append_op32_reg_mem(0, 0x29, $_[2], $_[1]); }
sub sub16_mem_reg { $_[0]->_append_op16_reg_mem(0, 0x29, $_[2], $_[1]); }
sub sub8_mem_reg  { $_[0]->_append_op8_reg_mem (0, 0x28, $_[2], $_[1]); }

sub sub64_reg_imm { shift->_append_mathop64_const(0x2D, 0x83, 0x81, 5, @_) }
sub sub32_reg_imm { shift->_append_mathop32_const(0x2D, 0x83, 0x81, 5, @_) }
sub sub16_reg_imm { shift->_append_mathop16_const(0x2D, 0x83, 0x81, 5, @_) }
sub sub8_reg_imm  { shift->_append_mathop8_const (0x2C, 0x80, 5, @_) }

sub sub64_mem_imm { $_[0]->_append_mathop64_const_to_mem(0x83, 0x81, 5, $_[2], $_[1]) }
sub sub32_mem_imm { $_[0]->_append_mathop32_const_to_mem(0x83, 0x81, 5, $_[2], $_[1]) }
sub sub16_mem_imm { $_[0]->_append_mathop16_const_to_mem(0x83, 0x81, 5, $_[2], $_[1]) }
sub sub8_mem_imm  { $_[0]->_append_mathop8_const_to_mem (0x80, 5, $_[2], $_[1]) }

=head2 SBB

Subtract with borrow: like SUB, but also subtracts the carry flag.  Useful for multi-word
subtraction.

=over

=item C<sbb($dst, $src, $bits)>

=item C<sbb##_reg_reg($dest, $src)>

=item C<sbb##_reg_mem($reg, \@mem)>

=item C<sbb##_mem_reg(\@mem, $reg)>

=item C<sbb##_reg_imm($reg, $const)>

=item C<sbb##_mem_imm(\@mem, $const)>

=back

=cut

sub sbb { splice(@_,1,0,'sbb'); &_autodetect_signature_2 }

sub sbb64_reg_reg { $_[0]->_append_op64_reg_reg(0x19, $_[2], $_[1]) }
sub sbb32_reg_reg { $_[0]->_append_op32_reg_reg(0x19, $_[2], $_[1]) }
sub sbb16_reg_reg { $_[0]->_append_op16_reg_reg(0x19, $_[2], $_[1]) }
sub sbb8_reg_reg  { $_[0]->_append_op8_reg_reg (0x18, $_[2], $_[1]) }

sub sbb64_reg_mem { $_[0]->_append_op64_reg_mem(8, 0x1B, $_[1], $_[2]); }
sub sbb32_reg_mem { $_[0]->_append_op32_reg_mem(0, 0x1B, $_[1], $_[2]); }
sub sbb16_reg_mem { $_[0]->_append_op16_reg_mem(0, 0x1B, $_[1], $_[2]); }
sub sbb8_reg_mem  { $_[0]->_append_op8_reg_mem (0, 0x1A, $_[1], $_[2]); }

sub sbb64_mem_reg { $_[0]->_append_op64_reg_mem(8, 0x19, $_[2], $_[1]); }
sub sbb32_mem_reg { $_[0]->_append_op32_reg_mem(0, 0x19, $_[2], $_[1]); }
sub sbb16_mem_reg { $_[0]->_append_op16_reg_mem(0, 0x19, $_[2], $_[1]); }
sub sbb8_mem_reg  { $_[0]->_append_op8_reg_mem (0, 0x18, $_[2], $_[1]); }

sub sbb64_reg_imm { shift->_append_mathop64_const(0x1D, 0x83, 0x81, 3, @_) }
sub sbb32_reg_imm { shift->_append_mathop32_const(0x1D, 0x83, 0x81, 3, @_) }
sub sbb16_reg_imm { shift->_append_mathop16_const(0x1D, 0x83, 0x81, 3, @_) }
sub sbb8_reg_imm  { shift->_append_mathop8_const (0x1C, 0x80, 3, @_) }

sub sbb64_mem_imm { $_[0]->_append_mathop64_const_to_mem(0x83, 0x81, 3, $_[2], $_[1]) }
sub sbb32_mem_imm { $_[0]->_append_mathop32_const_to_mem(0x83, 0x81, 3, $_[2], $_[1]) }
sub sbb16_mem_imm { $_[0]->_append_mathop16_const_to_mem(0x83, 0x81, 3, $_[2], $_[1]) }
sub sbb8_mem_imm  { $_[0]->_append_mathop8_const_to_mem (0x80, 3, $_[2], $_[1]) }

=head2 AND

=over

=item C<and($dst, $src, $bits)>

=item C<and##_reg_reg($dest, $src)>

=item C<and##_reg_mem($reg, \@mem)>

=item C<and##_mem_reg(\@mem, $reg)>

=item C<and##_reg_imm($reg, $const)>

=item C<and##_mem_imm(\@mem, $const)>

=back

=cut

sub and { splice(@_,1,0,'and'); &_autodetect_signature_2 }

sub and64_reg_reg { $_[0]->_append_op64_reg_reg(0x21, $_[2], $_[1]) }
sub and32_reg_reg { $_[0]->_append_op32_reg_reg(0x21, $_[2], $_[1]) }
sub and16_reg_reg { $_[0]->_append_op16_reg_reg(0x21, $_[2], $_[1]) }
sub and8_reg_reg  { $_[0]->_append_op8_reg_reg (0x20, $_[2], $_[1]) }

sub and64_reg_mem { $_[0]->_append_op64_reg_mem(8, 0x23, $_[1], $_[2]); }
sub and32_reg_mem { $_[0]->_append_op32_reg_mem(0, 0x23, $_[1], $_[2]); }
sub and16_reg_mem { $_[0]->_append_op16_reg_mem(0, 0x23, $_[1], $_[2]); }
sub and8_reg_mem  { $_[0]->_append_op8_reg_mem (0, 0x22, $_[1], $_[2]); }

sub and64_mem_reg { $_[0]->_append_op64_reg_mem(8, 0x21, $_[2], $_[1]); }
sub and32_mem_reg { $_[0]->_append_op32_reg_mem(0, 0x21, $_[2], $_[1]); }
sub and16_mem_reg { $_[0]->_append_op16_reg_mem(0, 0x21, $_[2], $_[1]); }
sub and8_mem_reg  { $_[0]->_append_op8_reg_mem (0, 0x20, $_[2], $_[1]); }

sub and64_reg_imm { shift->_append_mathop64_const(0x25, 0x83, 0x81, 4, @_) }
sub and32_reg_imm { shift->_append_mathop32_const(0x25, 0x83, 0x81, 4, @_) }
sub and16_reg_imm { shift->_append_mathop16_const(0x25, 0x83, 0x81, 4, @_) }
sub and8_reg_imm  { shift->_append_mathop8_const (0x24, 0x80, 4, @_) }

sub and64_mem_imm { $_[0]->_append_mathop64_const_to_mem(0x83, 0x81, 4, $_[2], $_[1]) }
sub and32_mem_imm { $_[0]->_append_mathop32_const_to_mem(0x83, 0x81, 4, $_[2], $_[1]) }
sub and16_mem_imm { $_[0]->_append_mathop16_const_to_mem(0x83, 0x81, 4, $_[2], $_[1]) }
sub and8_mem_imm  { $_[0]->_append_mathop8_const_to_mem (0x80, 4, $_[2], $_[1]) }

=head2 OR

=over

=item C<or($dst, $src, $bits)>

=item C<or##_reg(reg64, reg64)>

=item C<or##_mem(reg64, base_reg64, displacement, index_reg64, scale)>

=item C<or##_to_mem(reg64, base_reg64, displacement, index_reg64, scale)>

=item C<or##_const(reg64, const)>

=item C<or##_const_to_mem(const, base_reg64, displacement, index_reg64, scale)>

=back

=cut

sub or { splice(@_,1,0,'or'); &_autodetect_signature_2 }

sub or64_reg_reg { $_[0]->_append_op64_reg_reg(0x09, $_[2], $_[1]) }
sub or32_reg_reg { $_[0]->_append_op32_reg_reg(0x09, $_[2], $_[1]) }
sub or16_reg_reg { $_[0]->_append_op16_reg_reg(0x09, $_[2], $_[1]) }
sub or8_reg_reg  { $_[0]->_append_op8_reg_reg (0x08, $_[2], $_[1]) }

sub or64_reg_mem { $_[0]->_append_op64_reg_mem(8, 0x0B, $_[1], $_[2]); }
sub or32_reg_mem { $_[0]->_append_op32_reg_mem(0, 0x0B, $_[1], $_[2]); }
sub or16_reg_mem { $_[0]->_append_op16_reg_mem(0, 0x0B, $_[1], $_[2]); }
sub or8_reg_mem  { $_[0]->_append_op8_reg_mem (0, 0x0A, $_[1], $_[2]); }

sub or64_mem_reg { $_[0]->_append_op64_reg_mem(8, 0x09, $_[2], $_[1]); }
sub or32_mem_reg { $_[0]->_append_op32_reg_mem(0, 0x09, $_[2], $_[1]); }
sub or16_mem_reg { $_[0]->_append_op16_reg_mem(0, 0x09, $_[2], $_[1]); }
sub or8_mem_reg  { $_[0]->_append_op8_reg_mem (0, 0x08, $_[2], $_[1]); }

sub or64_reg_imm { shift->_append_mathop64_const(0x0D, 0x83, 0x81, 1, @_) }
sub or32_reg_imm { shift->_append_mathop32_const(0x0D, 0x83, 0x81, 1, @_) }
sub or16_reg_imm { shift->_append_mathop16_const(0x0D, 0x83, 0x81, 1, @_) }
sub or8_reg_imm  { shift->_append_mathop8_const (0x0C, 0x80, 1, @_) }

sub or64_mem_imm { $_[0]->_append_mathop64_const_to_mem(0x83, 0x81, 1, $_[2], $_[1]) }
sub or32_mem_imm { $_[0]->_append_mathop32_const_to_mem(0x83, 0x81, 1, $_[2], $_[1]) }
sub or16_mem_imm { $_[0]->_append_mathop16_const_to_mem(0x83, 0x81, 1, $_[2], $_[1]) }
sub or8_mem_imm  { $_[0]->_append_mathop8_const_to_mem (0x80, 1, $_[2], $_[1]) }

=head2 XOR

=over

=item C<xor($dst, $src, $bits)>

=item C<xor##_reg(reg64, reg64)>

=item C<xor##_mem(reg64, base_reg64, displacement, index_reg64, scale)>

=item C<xor##_to_mem(reg64, base_reg64, displacement, index_reg64, scale)>

=item C<xor##_const(reg64, const)>

=item C<xor##_const_to_mem(const, base_reg64, displacement, index_reg64, scale)>

=back

=cut

sub xor { splice(@_,1,0,'xor'); &_autodetect_signature_2 }

sub xor64_reg_reg { $_[0]->_append_op64_reg_reg(0x31, $_[2], $_[1]) }
sub xor32_reg_reg { $_[0]->_append_op32_reg_reg(0x31, $_[2], $_[1]) }
sub xor16_reg_reg { $_[0]->_append_op16_reg_reg(0x31, $_[2], $_[1]) }
sub xor8_reg_reg  { $_[0]->_append_op8_reg_reg (0x30, $_[2], $_[1]) }

sub xor64_reg_mem { $_[0]->_append_op64_reg_mem(8, 0x33, $_[1], $_[2]); }
sub xor32_reg_mem { $_[0]->_append_op32_reg_mem(0, 0x33, $_[1], $_[2]); }
sub xor16_reg_mem { $_[0]->_append_op16_reg_mem(0, 0x33, $_[1], $_[2]); }
sub xor8_reg_mem  { $_[0]->_append_op8_reg_mem (0, 0x32, $_[1], $_[2]); }

sub xor64_mem_reg { $_[0]->_append_op64_reg_mem(8, 0x31, $_[2], $_[1]); }
sub xor32_mem_reg { $_[0]->_append_op32_reg_mem(0, 0x31, $_[2], $_[1]); }
sub xor16_mem_reg { $_[0]->_append_op16_reg_mem(0, 0x31, $_[2], $_[1]); }
sub xor8_mem_reg  { $_[0]->_append_op8_reg_mem (0, 0x30, $_[2], $_[1]); }

sub xor64_reg_imm { shift->_append_mathop64_const(0x35, 0x83, 0x81, 6, @_) }
sub xor32_reg_imm { shift->_append_mathop32_const(0x35, 0x83, 0x81, 6, @_) }
sub xor16_reg_imm { shift->_append_mathop16_const(0x35, 0x83, 0x81, 6, @_) }
sub xor8_reg_imm  { shift->_append_mathop8_const (0x34, 0x80, 6, @_) }

sub xor64_mem_imm { $_[0]->_append_mathop64_const_to_mem(0x83, 0x81, 6, $_[2], $_[1]) }
sub xor32_mem_imm { $_[0]->_append_mathop32_const_to_mem(0x83, 0x81, 6, $_[2], $_[1]) }
sub xor16_mem_imm { $_[0]->_append_mathop16_const_to_mem(0x83, 0x81, 6, $_[2], $_[1]) }
sub xor8_mem_imm  { $_[0]->_append_mathop8_const_to_mem (0x80, 6, $_[2], $_[1]) }

=head2 SHL

Shift left by a constant or the CL register.  The shift is at most 63 bits for
64-bit register, or 31 bits otherwise.

The generic methods C<shl>, C<shr>, and C<sar> accept either a constant or the CL register
as the count: C<< shl($reg, 5) >>, C<< shl($reg, 'cl') >>.  When the destination is a
L<memory location|/MEMORY LOCATIONS> the width must be given, as in C<< shl(\@mem, 'cl', 32) >>, because it
can't be taken from the count.  No other register can hold the count.

=over

=item C<shl($dst, $src, $bits)>

=item C<shl##_reg_imm( $reg, $const )>

=item C<shl##_mem_imm( \@mem, $const )>

=item C<shl##_reg_cl( $reg )>

=item C<shl##_mem_cl( \@mem )>

=back

=cut

# _append_shiftop_reg_imm( $bitwidth, $opcode_1, $opcode_imm, $opreg, $reg, $immed )
#
# Shift instructions often have a special case for shifting by 1.  This utility method
# selects that opcode if the immediate value is 1.
#
# It also allows the immediate to be an expression, though I doubt that will ever happen...
# Immediate values are always a single byte, and the processor masks them to 0..63
# so the upper bits are irrelevant.
sub _append_shiftop_reg_imm {
	my ($self, $bits, $opcode_sh1, $opcode_imm, $opreg, $reg, $immed)= @_;
	
	# Select appropriate opcode
	my $op= $immed eq 1? $opcode_sh1 : $opcode_imm;
	
	$bits == 64?   $self->_append_op64_regnum_reg(8, $op, $opreg, $reg)
	: $bits == 32? $self->_append_op32_regnum_reg($op, $opreg, $reg)
	: $bits == 16? $self->_append_op16_regnum_reg($op, $opreg, $reg)
	:              $self->_append_op8_regnum_reg($op, $opreg, $reg);
	
	# If not using the shift-one opcode, append an immediate byte.
	unless ($immed eq 1) {
		$self->{_buf} .= pack('C', ref $immed? 0 : $immed);
		$self->_mark_unresolved(-1, encode => '_repack', bits => 8, value => $immed)
			if ref $immed;
	}
	
	$self;
}

# _append_shiftop_mem_imm
#
# Same as above, for memory locations
sub _append_shiftop_mem_imm {
	my ($self, $bits, $opcode_sh1, $opcode_imm, $opreg, $mem, $immed)= @_;

	# Select appropriate opcode
	my $op= $immed eq 1? $opcode_sh1 : $opcode_imm;
	$self->_append_op_reg_mem($bits == 16? "\x66" : undef, $bits == 64? 8 : 0, $op, $opreg, $mem);
	
	# If not using the shift-one opcode, append an immediate byte.
	unless ($immed eq 1) {
		$self->{_buf} .= pack('C', ref $immed? 0 : $immed);
		$self->_mark_unresolved(-1, encode => '_repack', bits => 8, value => $immed)
			if ref $immed;
	}
	
	$self;
}

# Generic dispatch for the shift instructions.  The count may be the CL register, so it
# must not be what determines the width of a memory operand.
sub _autodetect_shift {
	my ($self, $opname, $dst, $count, $bits)= @_;
	croak "Can't determine bit-width of ".uc($opname)." instruction. "
	     ."Use ->$opname(\\\@mem, \$count, \$bits) to clarify, when the destination is memory"
		if ref $dst eq 'ARRAY' && !defined $bits;
	$self->_autodetect_signature($opname, $bits, $dst, $count);
}

# When the count is a register, the generic methods look for NN_reg_reg or NN_mem_reg.
# These are trampolines to the NN_reg_cl and NN_mem_cl methods, and accept only CL.
sub _declare_shift_by_register {
	for my $op (@_) {
		for my $bits (64, 32, 16, 8) {
			for my $dst (qw( reg mem )) {
				my $by_cl= "${op}${bits}_${dst}_cl";
				no strict 'refs';
				*{"${op}${bits}_${dst}_reg"}= sub {
					defined $_[2] && lc $_[2] eq 'cl'
						or croak uc($op)." takes its count from a constant or the CL register, not "
							.(defined $_[2]? $_[2] : 'undef');
					$_[0]->$by_cl($_[1]);
				};
			}
		}
	}
}
_declare_shift_by_register(qw( shl shr sar ));

sub shl { splice(@_,1,0,'shl'); &_autodetect_shift }

sub shl64_reg_imm { $_[0]->_append_shiftop_reg_imm(64, 0xD1, 0xC1, 4, $_[1], $_[2]) }
sub shl32_reg_imm { $_[0]->_append_shiftop_reg_imm(32, 0xD1, 0xC1, 4, $_[1], $_[2]) }
sub shl16_reg_imm { $_[0]->_append_shiftop_reg_imm(16, 0xD1, 0xC1, 4, $_[1], $_[2]) }
sub shl8_reg_imm  { $_[0]->_append_shiftop_reg_imm( 8, 0xD0, 0xC0, 4, $_[1], $_[2]) }

sub shl64_mem_imm { $_[0]->_append_shiftop_mem_imm(64, 0xD1, 0xC1, 4, $_[1], $_[2]) }
sub shl32_mem_imm { $_[0]->_append_shiftop_mem_imm(32, 0xD1, 0xC1, 4, $_[1], $_[2]) }
sub shl16_mem_imm { $_[0]->_append_shiftop_mem_imm(16, 0xD1, 0xC1, 4, $_[1], $_[2]) }
sub shl8_mem_imm  { $_[0]->_append_shiftop_mem_imm( 8, 0xD0, 0xC0, 4, $_[1], $_[2]) }

sub shl64_reg_cl  { $_[0]->_append_op64_regnum_reg(8, 0xD3, 4, $_[1]) }
sub shl32_reg_cl  { $_[0]->_append_op32_regnum_reg(0xD3, 4, $_[1]) }
sub shl16_reg_cl  { $_[0]->_append_op16_regnum_reg(0xD3, 4, $_[1]) }
sub shl8_reg_cl   { $_[0]->_append_op8_regnum_reg (0xD2, 4, $_[1]) }

sub shl64_mem_cl  { $_[0]->_append_op_reg_mem(undef, 8, 0xD3, 4, $_[1]) }
sub shl32_mem_cl  { $_[0]->_append_op_reg_mem(undef, 0, 0xD3, 4, $_[1]) }
sub shl16_mem_cl  { $_[0]->_append_op_reg_mem("\x66",0, 0xD3, 4, $_[1]) }
sub shl8_mem_cl   { $_[0]->_append_op_reg_mem(undef, 0, 0xD2, 4, $_[1]) }

=head2 SHR

Shift right by a constant or the CL register.  The shift is at most 63 bits for
64-bit register, or 31 bits otherwise.

=over

=item C<shr($dst, $src, $bits)>

=item C<shr##_reg_imm( $reg, $const )>

=item C<shr##_mem_imm( \@mem, $const )>

=item C<shr##_reg_cl( $reg, 'cl' // undef )>

=item C<shr##_mem_cl( \@mem, 'cl' // undef )>

=back

=cut

sub shr { splice(@_,1,0,'shr'); &_autodetect_shift }

sub shr64_reg_imm { $_[0]->_append_shiftop_reg_imm(64, 0xD1, 0xC1, 5, $_[1], $_[2]) }
sub shr32_reg_imm { $_[0]->_append_shiftop_reg_imm(32, 0xD1, 0xC1, 5, $_[1], $_[2]) }
sub shr16_reg_imm { $_[0]->_append_shiftop_reg_imm(16, 0xD1, 0xC1, 5, $_[1], $_[2]) }
sub shr8_reg_imm  { $_[0]->_append_shiftop_reg_imm( 8, 0xD0, 0xC0, 5, $_[1], $_[2]) }

sub shr64_reg_cl  { $_[0]->_append_op64_regnum_reg(8, 0xD3, 5, $_[1]) }
sub shr32_reg_cl  { $_[0]->_append_op32_regnum_reg(0xD3, 5, $_[1]) }
sub shr16_reg_cl  { $_[0]->_append_op16_regnum_reg(0xD3, 5, $_[1]) }
sub shr8_reg_cl   { $_[0]->_append_op8_regnum_reg (0xD2, 5, $_[1]) }

sub shr64_mem_imm { $_[0]->_append_shiftop_mem_imm(64, 0xD1, 0xC1, 5, $_[1], $_[2]) }
sub shr32_mem_imm { $_[0]->_append_shiftop_mem_imm(32, 0xD1, 0xC1, 5, $_[1], $_[2]) }
sub shr16_mem_imm { $_[0]->_append_shiftop_mem_imm(16, 0xD1, 0xC1, 5, $_[1], $_[2]) }
sub shr8_mem_imm  { $_[0]->_append_shiftop_mem_imm( 8, 0xD0, 0xC0, 5, $_[1], $_[2]) }

sub shr64_mem_cl  { $_[0]->_append_op_reg_mem(undef, 8, 0xD3, 5, $_[1]) }
sub shr32_mem_cl  { $_[0]->_append_op_reg_mem(undef, 0, 0xD3, 5, $_[1]) }
sub shr16_mem_cl  { $_[0]->_append_op_reg_mem("\x66",0, 0xD3, 5, $_[1]) }
sub shr8_mem_cl   { $_[0]->_append_op_reg_mem(undef, 0, 0xD2, 5, $_[1]) }

=head2 SAR

Shift "arithmetic" right by a constant or the CL register, and sign-extend
the left-most bits.
The shift is at most 63 bits for 64-bit register, or 31 bits otherwise.

=over

=item C<sar($dst, $src, $bits)>

=item C<sar##_reg_imm( $reg, $const )>

=item C<sar##_mem_imm( \@mem, $const )>

=item C<sar##_reg_cl( $reg, 'cl' // undef )>

=item C<sar##_mem_cl( \@mem, 'cl' // undef )>

=back

=cut

sub sar { splice(@_,1,0,'sar'); &_autodetect_shift }

sub sar64_reg_imm { $_[0]->_append_shiftop_reg_imm(64, 0xD1, 0xC1, 7, $_[1], $_[2]) }
sub sar32_reg_imm { $_[0]->_append_shiftop_reg_imm(32, 0xD1, 0xC1, 7, $_[1], $_[2]) }
sub sar16_reg_imm { $_[0]->_append_shiftop_reg_imm(16, 0xD1, 0xC1, 7, $_[1], $_[2]) }
sub sar8_reg_imm  { $_[0]->_append_shiftop_reg_imm( 8, 0xD0, 0xC0, 7, $_[1], $_[2]) }

sub sar64_reg_cl  { $_[0]->_append_op64_regnum_reg(8, 0xD3, 7, $_[1]) }
sub sar32_reg_cl  { $_[0]->_append_op32_regnum_reg(0xD3, 7, $_[1]) }
sub sar16_reg_cl  { $_[0]->_append_op16_regnum_reg(0xD3, 7, $_[1]) }
sub sar8_reg_cl   { $_[0]->_append_op8_regnum_reg (0xD2, 7, $_[1]) }

sub sar64_mem_imm { $_[0]->_append_shiftop_mem_imm(64, 0xD1, 0xC1, 7, $_[1], $_[2]) }
sub sar32_mem_imm { $_[0]->_append_shiftop_mem_imm(32, 0xD1, 0xC1, 7, $_[1], $_[2]) }
sub sar16_mem_imm { $_[0]->_append_shiftop_mem_imm(16, 0xD1, 0xC1, 7, $_[1], $_[2]) }
sub sar8_mem_imm  { $_[0]->_append_shiftop_mem_imm( 8, 0xD0, 0xC0, 7, $_[1], $_[2]) }

sub sar64_mem_cl  { $_[0]->_append_op_reg_mem(undef, 8, 0xD3, 7, $_[1]) }
sub sar32_mem_cl  { $_[0]->_append_op_reg_mem(undef, 0, 0xD3, 7, $_[1]) }
sub sar16_mem_cl  { $_[0]->_append_op_reg_mem("\x66",0, 0xD3, 7, $_[1]) }
sub sar8_mem_cl   { $_[0]->_append_op_reg_mem(undef, 0, 0xD2, 7, $_[1]) }

=head2 ROL, ROR, RCL, RCR

Rotate left or right by a constant or the CL register.  ROL and ROR rotate the bits of the
operand itself.  RCL and RCR rotate through the carry flag, as if it were one extra bit of
the operand.  These take the same arguments as L</SHL>, including the CL register as the
count for the generic methods.

=over

=item C<rol($dst, $count, $bits)>, C<ror(...)>, C<rcl(...)>, C<rcr(...)>

=item C<rol##_reg_imm( $reg, $const )>, C<ror##_reg_imm>, C<rcl##_reg_imm>, C<rcr##_reg_imm>

=item C<rol##_mem_imm( \@mem, $const )>, C<ror##_mem_imm>, C<rcl##_mem_imm>, C<rcr##_mem_imm>

=item C<rol##_reg_cl( $reg )>, C<ror##_reg_cl>, C<rcl##_reg_cl>, C<rcr##_reg_cl>

=item C<rol##_mem_cl( \@mem )>, C<ror##_mem_cl>, C<rcl##_mem_cl>, C<rcr##_mem_cl>

=back

=cut

_declare_shift_by_register(qw( rol ror rcl rcr ));

sub rol { splice(@_,1,0,'rol'); &_autodetect_shift }

sub rol64_reg_imm { $_[0]->_append_shiftop_reg_imm(64, 0xD1, 0xC1, 0, $_[1], $_[2]) }
sub rol32_reg_imm { $_[0]->_append_shiftop_reg_imm(32, 0xD1, 0xC1, 0, $_[1], $_[2]) }
sub rol16_reg_imm { $_[0]->_append_shiftop_reg_imm(16, 0xD1, 0xC1, 0, $_[1], $_[2]) }
sub rol8_reg_imm  { $_[0]->_append_shiftop_reg_imm( 8, 0xD0, 0xC0, 0, $_[1], $_[2]) }

sub rol64_mem_imm { $_[0]->_append_shiftop_mem_imm(64, 0xD1, 0xC1, 0, $_[1], $_[2]) }
sub rol32_mem_imm { $_[0]->_append_shiftop_mem_imm(32, 0xD1, 0xC1, 0, $_[1], $_[2]) }
sub rol16_mem_imm { $_[0]->_append_shiftop_mem_imm(16, 0xD1, 0xC1, 0, $_[1], $_[2]) }
sub rol8_mem_imm  { $_[0]->_append_shiftop_mem_imm( 8, 0xD0, 0xC0, 0, $_[1], $_[2]) }

sub rol64_reg_cl  { $_[0]->_append_op64_regnum_reg(8, 0xD3, 0, $_[1]) }
sub rol32_reg_cl  { $_[0]->_append_op32_regnum_reg(0xD3, 0, $_[1]) }
sub rol16_reg_cl  { $_[0]->_append_op16_regnum_reg(0xD3, 0, $_[1]) }
sub rol8_reg_cl   { $_[0]->_append_op8_regnum_reg (0xD2, 0, $_[1]) }

sub rol64_mem_cl  { $_[0]->_append_op_reg_mem(undef, 8, 0xD3, 0, $_[1]) }
sub rol32_mem_cl  { $_[0]->_append_op_reg_mem(undef, 0, 0xD3, 0, $_[1]) }
sub rol16_mem_cl  { $_[0]->_append_op_reg_mem("\x66",0, 0xD3, 0, $_[1]) }
sub rol8_mem_cl   { $_[0]->_append_op_reg_mem(undef, 0, 0xD2, 0, $_[1]) }

sub ror { splice(@_,1,0,'ror'); &_autodetect_shift }

sub ror64_reg_imm { $_[0]->_append_shiftop_reg_imm(64, 0xD1, 0xC1, 1, $_[1], $_[2]) }
sub ror32_reg_imm { $_[0]->_append_shiftop_reg_imm(32, 0xD1, 0xC1, 1, $_[1], $_[2]) }
sub ror16_reg_imm { $_[0]->_append_shiftop_reg_imm(16, 0xD1, 0xC1, 1, $_[1], $_[2]) }
sub ror8_reg_imm  { $_[0]->_append_shiftop_reg_imm( 8, 0xD0, 0xC0, 1, $_[1], $_[2]) }

sub ror64_mem_imm { $_[0]->_append_shiftop_mem_imm(64, 0xD1, 0xC1, 1, $_[1], $_[2]) }
sub ror32_mem_imm { $_[0]->_append_shiftop_mem_imm(32, 0xD1, 0xC1, 1, $_[1], $_[2]) }
sub ror16_mem_imm { $_[0]->_append_shiftop_mem_imm(16, 0xD1, 0xC1, 1, $_[1], $_[2]) }
sub ror8_mem_imm  { $_[0]->_append_shiftop_mem_imm( 8, 0xD0, 0xC0, 1, $_[1], $_[2]) }

sub ror64_reg_cl  { $_[0]->_append_op64_regnum_reg(8, 0xD3, 1, $_[1]) }
sub ror32_reg_cl  { $_[0]->_append_op32_regnum_reg(0xD3, 1, $_[1]) }
sub ror16_reg_cl  { $_[0]->_append_op16_regnum_reg(0xD3, 1, $_[1]) }
sub ror8_reg_cl   { $_[0]->_append_op8_regnum_reg (0xD2, 1, $_[1]) }

sub ror64_mem_cl  { $_[0]->_append_op_reg_mem(undef, 8, 0xD3, 1, $_[1]) }
sub ror32_mem_cl  { $_[0]->_append_op_reg_mem(undef, 0, 0xD3, 1, $_[1]) }
sub ror16_mem_cl  { $_[0]->_append_op_reg_mem("\x66",0, 0xD3, 1, $_[1]) }
sub ror8_mem_cl   { $_[0]->_append_op_reg_mem(undef, 0, 0xD2, 1, $_[1]) }

sub rcl { splice(@_,1,0,'rcl'); &_autodetect_shift }

sub rcl64_reg_imm { $_[0]->_append_shiftop_reg_imm(64, 0xD1, 0xC1, 2, $_[1], $_[2]) }
sub rcl32_reg_imm { $_[0]->_append_shiftop_reg_imm(32, 0xD1, 0xC1, 2, $_[1], $_[2]) }
sub rcl16_reg_imm { $_[0]->_append_shiftop_reg_imm(16, 0xD1, 0xC1, 2, $_[1], $_[2]) }
sub rcl8_reg_imm  { $_[0]->_append_shiftop_reg_imm( 8, 0xD0, 0xC0, 2, $_[1], $_[2]) }

sub rcl64_mem_imm { $_[0]->_append_shiftop_mem_imm(64, 0xD1, 0xC1, 2, $_[1], $_[2]) }
sub rcl32_mem_imm { $_[0]->_append_shiftop_mem_imm(32, 0xD1, 0xC1, 2, $_[1], $_[2]) }
sub rcl16_mem_imm { $_[0]->_append_shiftop_mem_imm(16, 0xD1, 0xC1, 2, $_[1], $_[2]) }
sub rcl8_mem_imm  { $_[0]->_append_shiftop_mem_imm( 8, 0xD0, 0xC0, 2, $_[1], $_[2]) }

sub rcl64_reg_cl  { $_[0]->_append_op64_regnum_reg(8, 0xD3, 2, $_[1]) }
sub rcl32_reg_cl  { $_[0]->_append_op32_regnum_reg(0xD3, 2, $_[1]) }
sub rcl16_reg_cl  { $_[0]->_append_op16_regnum_reg(0xD3, 2, $_[1]) }
sub rcl8_reg_cl   { $_[0]->_append_op8_regnum_reg (0xD2, 2, $_[1]) }

sub rcl64_mem_cl  { $_[0]->_append_op_reg_mem(undef, 8, 0xD3, 2, $_[1]) }
sub rcl32_mem_cl  { $_[0]->_append_op_reg_mem(undef, 0, 0xD3, 2, $_[1]) }
sub rcl16_mem_cl  { $_[0]->_append_op_reg_mem("\x66",0, 0xD3, 2, $_[1]) }
sub rcl8_mem_cl   { $_[0]->_append_op_reg_mem(undef, 0, 0xD2, 2, $_[1]) }

sub rcr { splice(@_,1,0,'rcr'); &_autodetect_shift }

sub rcr64_reg_imm { $_[0]->_append_shiftop_reg_imm(64, 0xD1, 0xC1, 3, $_[1], $_[2]) }
sub rcr32_reg_imm { $_[0]->_append_shiftop_reg_imm(32, 0xD1, 0xC1, 3, $_[1], $_[2]) }
sub rcr16_reg_imm { $_[0]->_append_shiftop_reg_imm(16, 0xD1, 0xC1, 3, $_[1], $_[2]) }
sub rcr8_reg_imm  { $_[0]->_append_shiftop_reg_imm( 8, 0xD0, 0xC0, 3, $_[1], $_[2]) }

sub rcr64_mem_imm { $_[0]->_append_shiftop_mem_imm(64, 0xD1, 0xC1, 3, $_[1], $_[2]) }
sub rcr32_mem_imm { $_[0]->_append_shiftop_mem_imm(32, 0xD1, 0xC1, 3, $_[1], $_[2]) }
sub rcr16_mem_imm { $_[0]->_append_shiftop_mem_imm(16, 0xD1, 0xC1, 3, $_[1], $_[2]) }
sub rcr8_mem_imm  { $_[0]->_append_shiftop_mem_imm( 8, 0xD0, 0xC0, 3, $_[1], $_[2]) }

sub rcr64_reg_cl  { $_[0]->_append_op64_regnum_reg(8, 0xD3, 3, $_[1]) }
sub rcr32_reg_cl  { $_[0]->_append_op32_regnum_reg(0xD3, 3, $_[1]) }
sub rcr16_reg_cl  { $_[0]->_append_op16_regnum_reg(0xD3, 3, $_[1]) }
sub rcr8_reg_cl   { $_[0]->_append_op8_regnum_reg (0xD2, 3, $_[1]) }

sub rcr64_mem_cl  { $_[0]->_append_op_reg_mem(undef, 8, 0xD3, 3, $_[1]) }
sub rcr32_mem_cl  { $_[0]->_append_op_reg_mem(undef, 0, 0xD3, 3, $_[1]) }
sub rcr16_mem_cl  { $_[0]->_append_op_reg_mem("\x66",0, 0xD3, 3, $_[1]) }
sub rcr8_mem_cl   { $_[0]->_append_op_reg_mem(undef, 0, 0xD2, 3, $_[1]) }

=head2 BSWAP

Reverse the byte order of a 32-bit or 64-bit register.  The instruction has no 16-bit form;
to swap the two bytes of a 16-bit register, rotate it by 8 with L<rol16_reg_imm|/ROL, ROR, RCL, RCR>.

=over

=item C<bswap($reg)>

=item C<bswap64($reg)>

=item C<bswap32($reg)>

=back

=cut

sub bswap {
	my ($self, $reg)= @_;
	defined $reg && defined $regnum64{$reg}? $self->bswap64($reg)
		: defined $reg && defined $regnum32{$reg}? $self->bswap32($reg)
		: croak "BSWAP requires a 32-bit or 64-bit register";
}

sub bswap64 {
	my ($self, $reg)= @_;
	$reg= $regnum64{$reg} // croak("$reg is not a 64-bit register");
	$self->{_buf} .= pack('CCC', 0x48 | (($reg & 8) >> 3), 0x0F, 0xC8 | ($reg & 7));
	$self;
}

sub bswap32 {
	my ($self, $reg)= @_;
	$reg= $regnum32{$reg} // croak("$reg is not a 32-bit register");
	$self->{_buf} .= ($reg & 8)? pack('CCC', 0x41, 0x0F, 0xC8 | ($reg & 7))
		: pack('CC', 0x0F, 0xC8 | ($reg & 7));
	$self;
}

=head2 XCHG

Exchange the contents of two registers, or of a register and a L<memory location|/MEMORY LOCATIONS>.
An exchange with memory is always atomic, as if it had the L</lock> prefix.

=over

=item C<xchg($a, $b, $bits)>

=item C<xchg##_reg_reg($reg1, $reg2)>

=item C<xchg##_reg_mem($reg, \@mem)>

=item C<xchg##_mem_reg(\@mem, $reg)>

=back

=cut

sub xchg { splice(@_,1,0,'xchg'); &_autodetect_signature_2 }

sub xchg64_reg_reg { $_[0]->_append_xchg_reg_reg(64, \%regnum64, $_[1], $_[2]) }
sub xchg32_reg_reg { $_[0]->_append_xchg_reg_reg(32, \%regnum32, $_[1], $_[2]) }
sub xchg16_reg_reg { $_[0]->_append_xchg_reg_reg(16, \%regnum16, $_[1], $_[2]) }
sub xchg8_reg_reg  { $_[0]->_append_op8_reg_reg (0x86, $_[2], $_[1]) }

sub xchg64_reg_mem { $_[0]->_append_op64_reg_mem(8, 0x87, $_[1], $_[2]); }
sub xchg32_reg_mem { $_[0]->_append_op32_reg_mem(0, 0x87, $_[1], $_[2]); }
sub xchg16_reg_mem { $_[0]->_append_op16_reg_mem(0, 0x87, $_[1], $_[2]); }
sub xchg8_reg_mem  { $_[0]->_append_op8_reg_mem (0, 0x86, $_[1], $_[2]); }

sub xchg64_mem_reg { $_[0]->_append_op64_reg_mem(8, 0x87, $_[2], $_[1]); }
sub xchg32_mem_reg { $_[0]->_append_op32_reg_mem(0, 0x87, $_[2], $_[1]); }
sub xchg16_mem_reg { $_[0]->_append_op16_reg_mem(0, 0x87, $_[2], $_[1]); }
sub xchg8_mem_reg  { $_[0]->_append_op8_reg_mem (0, 0x86, $_[2], $_[1]); }

sub _append_xchg_reg_reg {
	my ($self, $bits, $regnum, $reg1, $reg2)= @_;
	my $r1= $regnum->{$reg1} // croak("$reg1 is not a $bits-bit register");
	my $r2= $regnum->{$reg2} // croak("$reg2 is not a $bits-bit register");
	my ($acc1, $acc2)= (!($r1 & 0xF), !($r2 & 0xF));
	# An exchange with the accumulator has a one-byte opcode.  The exception is
	# "xchg eax, eax": that opcode is NOP, which would not clear the upper half of RAX.
	if (($acc1 || $acc2) && !($bits == 32 && $acc1 && $acc2)) {
		my $other= $acc1? $r2 : $r1;
		my $rex= ($bits == 64? 8 : 0) | (($other & 8) >> 3);
		$self->{_buf} .= "\x66" if $bits == 16;
		$self->{_buf} .= $rex? pack('CC', 0x40 | $rex, 0x90 | ($other & 7)) : pack('C', 0x90 | ($other & 7));
		return $self;
	}
	return $bits == 64? $self->_append_op64_reg_reg(0x87, $reg2, $reg1)
		: $bits == 32? $self->_append_op32_reg_reg(0x87, $reg2, $reg1)
		:              $self->_append_op16_reg_reg(0x87, $reg2, $reg1);
}

=head2 CMP

Like SUB, but don't modify any arguments, just update RFLAGS.

=over

=item C<cmp($dst, $src, $bits)>

=item C<cmp##_reg_reg($dest, $src)>

=item C<cmp##_reg_mem($reg, \@mem)>

Subtract mem (second args) from reg (first arg)

=item cmp##_mem_reg(\@mem, $reg);

Subtract reg (first arg) from mem (second args)

=item cmp##_reg_imm($reg, $const)

Subtract const from reg

=item cmp##_mem_imm(\@mem, $const)

Subtract const from contents of mem address

=back

=cut

sub cmp { splice(@_,1,0,'cmp'); &_autodetect_signature_2 }

sub cmp64_reg_reg { $_[0]->_append_op64_reg_reg(0x39, $_[2], $_[1]) }
sub cmp32_reg_reg { $_[0]->_append_op32_reg_reg(0x39, $_[2], $_[1]) }
sub cmp16_reg_reg { $_[0]->_append_op16_reg_reg(0x39, $_[2], $_[1]) }
sub cmp8_reg_reg  { $_[0]->_append_op8_reg_reg (0x38, $_[2], $_[1]) }

sub cmp64_reg_mem { $_[0]->_append_op64_reg_mem(8, 0x3B, $_[1], $_[2]); }
sub cmp32_reg_mem { $_[0]->_append_op32_reg_mem(0, 0x3B, $_[1], $_[2]); }
sub cmp16_reg_mem { $_[0]->_append_op16_reg_mem(0, 0x3B, $_[1], $_[2]); }
sub cmp8_reg_mem  { $_[0]->_append_op8_reg_mem (0, 0x3A, $_[1], $_[2]); }

sub cmp64_mem_reg { $_[0]->_append_op64_reg_mem(8, 0x39, $_[2], $_[1]); }
sub cmp32_mem_reg { $_[0]->_append_op32_reg_mem(0, 0x39, $_[2], $_[1]); }
sub cmp16_mem_reg { $_[0]->_append_op16_reg_mem(0, 0x39, $_[2], $_[1]); }
sub cmp8_mem_reg  { $_[0]->_append_op8_reg_mem (0, 0x38, $_[2], $_[1]); }

sub cmp64_reg_imm { shift->_append_mathop64_const(0x3D, 0x83, 0x81, 7, @_) }
sub cmp32_reg_imm { shift->_append_mathop32_const(0x3D, 0x83, 0x81, 7, @_) }
sub cmp16_reg_imm { shift->_append_mathop16_const(0x3D, 0x83, 0x81, 7, @_) }
sub cmp8_reg_imm  { shift->_append_mathop8_const (0x3C, 0x80, 7, @_) }

sub cmp64_mem_imm { $_[0]->_append_mathop64_const_to_mem(0x83, 0x81, 7, $_[2], $_[1]) }
sub cmp32_mem_imm { $_[0]->_append_mathop32_const_to_mem(0x83, 0x81, 7, $_[2], $_[1]) }
sub cmp16_mem_imm { $_[0]->_append_mathop16_const_to_mem(0x83, 0x81, 7, $_[2], $_[1]) }
sub cmp8_mem_imm  { $_[0]->_append_mathop8_const_to_mem (0x80, 7, $_[2], $_[1]) }

=head2 TEST

Like AND, but don't modify any arguments, just update flags.
Note that order of arguments does not matter, and there is no "to_mem" variant.

=over

=item C<test($dst, $src, $bits)>

=item C<test##_reg_reg($dest, $src)>

=item C<test##_reg_mem($reg, \@mem)>

=item C<test##_reg_imm($reg, $const)>

=item C<test##_mem_imm(\@mem, $const)>

=back

=cut

sub test { splice(@_,1,0,'test'); &_autodetect_signature_2 }

sub test64_reg_reg { $_[0]->_append_op64_reg_reg(0x85, $_[2], $_[1]) }
sub test32_reg_reg { $_[0]->_append_op32_reg_reg(0x85, $_[2], $_[1]) }
sub test16_reg_reg { $_[0]->_append_op16_reg_reg(0x85, $_[2], $_[1]) }
sub test8_reg_reg  { $_[0]->_append_op8_reg_reg (0x84, $_[2], $_[1]) }

sub test64_reg_mem { $_[0]->_append_op64_reg_mem(8, 0x85, $_[1], $_[2]); }
sub test32_reg_mem { $_[0]->_append_op32_reg_mem(0, 0x85, $_[1], $_[2]); }
sub test16_reg_mem { $_[0]->_append_op16_reg_mem(0, 0x85, $_[1], $_[2]); }
sub test8_reg_mem  { $_[0]->_append_op8_reg_mem (0, 0x84, $_[1], $_[2]); }

sub test64_reg_imm { $_[0]->_append_mathop64_const(0xA9, undef, 0xF7, 0, $_[1], $_[2]) }
sub test32_reg_imm { $_[0]->_append_mathop32_const(0xA9, undef, 0xF7, 0, $_[1], $_[2]) }
sub test16_reg_imm { $_[0]->_append_mathop16_const(0xA9, undef, 0xF7, 0, $_[1], $_[2]) }
sub test8_reg_imm  { $_[0]->_append_mathop8_const (0xA8, 0xF6, 0, $_[1], $_[2]) }

sub test64_mem_imm { $_[0]->_append_mathop64_const_to_mem(undef, 0xF7, 0, $_[2], $_[1]) }
sub test32_mem_imm { $_[0]->_append_mathop32_const_to_mem(undef, 0xF7, 0, $_[2], $_[1]) }
sub test16_mem_imm { $_[0]->_append_mathop16_const_to_mem(undef, 0xF7, 0, $_[2], $_[1]) }
sub test8_mem_imm  { $_[0]->_append_mathop8_const_to_mem (0xF6, 0, $_[2], $_[1]) }

=head2 DEC

=over

=item C<dec($operand, $bits)>

=item C<dec##_reg($reg)>

=item C<dec##_mem(\@mem)>

=back

=cut

sub dec { splice(@_,1,0,'dec'); &_autodetect_signature_1; }

sub dec64_reg { $_[0]->_append_op64_regnum_reg(8, 0xFF, 1, $_[1]) }
sub dec32_reg { $_[0]->_append_op32_regnum_reg(0xFF, 1, $_[1]) }
sub dec16_reg { $_[0]->_append_op16_regnum_reg(0xFF, 1, $_[1]) }
sub dec8_reg  { $_[0]->_append_op8_regnum_reg (0xFE, 1, $_[1]) }

sub dec64_mem { $_[0]->_append_op_reg_mem(undef, 8, 0xFF, 1, $_[1]) }
sub dec32_mem { $_[0]->_append_op_reg_mem(undef, 0, 0xFF, 1, $_[1]) }
sub dec16_mem { $_[0]->_append_op_reg_mem("\x66",0, 0xFF, 1, $_[1]) }
sub dec8_mem  { $_[0]->_append_op_reg_mem(undef, 0, 0xFE, 1, $_[1]) }

=head2 INC

=over

=item C<inc($operand, $bits)>

=item C<inc##_reg($reg)>

=item C<inc##_mem(\@mem)>

=back

=cut

sub inc { splice(@_,1,0,'inc'); &_autodetect_signature_1; }

sub inc64_reg { $_[0]->_append_op64_regnum_reg(8, 0xFF, 0, $_[1]) }
sub inc32_reg { $_[0]->_append_op32_regnum_reg(0xFF, 0, $_[1]) }
sub inc16_reg { $_[0]->_append_op16_regnum_reg(0xFF, 0, $_[1]) }
sub inc8_reg  { $_[0]->_append_op8_regnum_reg (0xFE, 0, $_[1]) }

sub inc64_mem { $_[0]->_append_op_reg_mem(undef, 8, 0xFF, 0, $_[1]) }
sub inc32_mem { $_[0]->_append_op_reg_mem(undef, 0, 0xFF, 0, $_[1]) }
sub inc16_mem { $_[0]->_append_op_reg_mem("\x66",0, 0xFF, 0, $_[1]) }
sub inc8_mem  { $_[0]->_append_op_reg_mem(undef, 0, 0xFE, 0, $_[1]) }

=head2 NOT

Flip all bits in a target register or memory location.

=over

=item C<notNN_reg($reg)>

=item C<notNN_mem(\@mem)>

=back

=cut

sub not { splice(@_,1,0,'not'); &_autodetect_signature_1; }

sub not64_reg { $_[0]->_append_op64_regnum_reg(8, 0xF7, 2, $_[1]) }
sub not32_reg { $_[0]->_append_op32_regnum_reg(0xF7, 2, $_[1]) }
sub not16_reg { $_[0]->_append_op16_regnum_reg(0xF7, 2, $_[1]) }
sub not8_reg  { $_[0]->_append_op8_regnum_reg (0xF6, 2, $_[1]) }

sub not64_mem { $_[0]->_append_op_reg_mem(undef, 8, 0xF7, 2, $_[1]) }
sub not32_mem { $_[0]->_append_op_reg_mem(undef, 0, 0xF7, 2, $_[1]) }
sub not16_mem { $_[0]->_append_op_reg_mem("\x66",0, 0xF7, 2, $_[1]) }
sub not8_mem  { $_[0]->_append_op_reg_mem(undef, 0, 0xF6, 2, $_[1]) }

=head2 NEG

Replace target register or memory location with signed negation (2's complement).

=over

=item C<neg##_reg($reg)>

=item C<neg##_mem(\@mem)>

=back

=cut

sub neg { splice(@_,1,0,'neg'); &_autodetect_signature_1; }

sub neg64_reg { $_[0]->_append_op64_regnum_reg(8,0xF7, 3, $_[1]) }
sub neg32_reg { $_[0]->_append_op32_regnum_reg(0xF7, 3, $_[1]) }
sub neg16_reg { $_[0]->_append_op16_regnum_reg(0xF7, 3, $_[1]) }
sub neg8_reg  { $_[0]->_append_op8_regnum_reg (0xF6, 3, $_[1]) }

sub neg64_mem { $_[0]->_append_op_reg_mem(undef, 8, 0xF7, 3, $_[1]) }
sub neg32_mem { $_[0]->_append_op_reg_mem(undef, 0, 0xF7, 3, $_[1]) }
sub neg16_mem { $_[0]->_append_op_reg_mem("\x66",0, 0xF7, 3, $_[1]) }
sub neg8_mem  { $_[0]->_append_op_reg_mem(undef, 0, 0xF6, 3, $_[1]) }

=head2 DIV, IDIV

=over

=item C<div##_reg($reg)>

Unsigned divide of _DX:_AX by a NN-bit register.  (divides AX into AL,AH for 8-bit) 

=item C<div##_mem(\@mem)>

Unsigned divide of _DX:_AX by a NN-bit memory value referenced by 64-bit registers

=item C<div##_reg($reg)>

Signed divide of _DX:_AX by a NN-bit register.  (divides AX into AL,AH for 8-bit)

=item C<div##_mem(\@mem)>

Signed divide of _DX:_AX by a NN-bit memory value referenced by 64-bit registers

=back

=cut

sub div  { splice(@_,1,0,'div' ); &_autodetect_signature_1; }
sub idiv { splice(@_,1,0,'idiv'); &_autodetect_signature_1; }

sub div64_reg { $_[0]->_append_op64_regnum_reg(8, 0xF7, 6, $_[1]) }
sub div32_reg { $_[0]->_append_op32_regnum_reg(0xF7, 6, $_[1]) }
sub div16_reg { $_[0]->_append_op16_regnum_reg(0xF7, 6, $_[1]) }
sub div8_reg  { $_[0]->_append_op8_regnum_reg (0xF6, 6, $_[1]) }

sub div64_mem { $_[0]->_append_op_reg_mem(undef, 8, 0xF7, 6, $_[1]) }
sub div32_mem { $_[0]->_append_op_reg_mem(undef, 0, 0xF7, 6, $_[1]) }
sub div16_mem { $_[0]->_append_op_reg_mem("\x66",0, 0xF7, 6, $_[1]) }
sub div8_mem  { $_[0]->_append_op_reg_mem(undef, 0, 0xF6, 6, $_[1]) }

sub idiv64_reg { $_[0]->_append_op64_regnum_reg(8,0xF7, 7, $_[1]) }
sub idiv32_reg { $_[0]->_append_op32_regnum_reg(0xF7, 7, $_[1]) }
sub idiv16_reg { $_[0]->_append_op16_regnum_reg(0xF7, 7, $_[1]) }
sub idiv8_reg  { $_[0]->_append_op8_regnum_reg (0xF6, 7, $_[1]) }

sub idiv64_mem { $_[0]->_append_op_reg_mem(undef, 8, 0xF7, 7, $_[1]) }
sub idiv32_mem { $_[0]->_append_op_reg_mem(undef, 0, 0xF7, 7, $_[1]) }
sub idiv16_mem { $_[0]->_append_op_reg_mem("\x66",0, 0xF7, 7, $_[1]) }
sub idiv8_mem  { $_[0]->_append_op_reg_mem(undef, 0, 0xF6, 7, $_[1]) }

=head2 MUL, IMUL

Unsigned (MUL) or signed (IMUL) multiply of the accumulator by a register or
L<memory location|/MEMORY LOCATIONS>.  The result is twice as wide as the operands: an 8-bit multiply of AL
puts the result in AX, and the wider ones multiply AX, EAX, or RAX and put the result in
DX:AX, EDX:EAX, or RDX:RAX.

=over

=item C<mul($operand, $bits)>, C<imul($operand, $bits)>

=item C<mul##_reg($reg)>, C<imul##_reg($reg)>

=item C<mul##_mem(\@mem)>, C<imul##_mem(\@mem)>

=item C<mul64_dxax_reg>, C<mul32_dxax_reg>, C<mul16_dxax_reg>, C<mul8_ax_reg>

Older names for C<mul##_reg>.

=back

IMUL also has forms that multiply into any 16, 32, or 64-bit register and keep only the low
half of the result, which is the same for signed and unsigned numbers.  With two operands the
destination is multiplied by the source.  With three, the destination receives the source
multiplied by a constant.  The source may be a register or a L<memory location|/MEMORY LOCATIONS>, and the
constant must fit in a signed 32-bit number (16-bit for the 16-bit form).

=over

=item C<imul($dst_reg, $src)>, C<imul($dst_reg, $src, $const)>

The generic C<imul> decides by its arguments: when the first argument is a
L<memory location|/MEMORY LOCATIONS> it is the one-operand form, optionally followed by C<$bits>; otherwise
all the arguments are operands.

=item C<imul##_reg_reg($dst, $src)>

=item C<imul##_reg_mem($dst, \@mem)>

=item C<imul##_reg_reg_imm($dst, $src, $const)>

=item C<imul##_reg_mem_imm($dst, \@mem, $const)>

=back

=cut

sub mul  { splice(@_,1,0,'mul' ); &_autodetect_signature_1; }

sub imul {
	my $self= shift;
	if (ref $_[0] eq 'ARRAY') {
		@_ == 1 || (@_ == 2 && looks_like_number($_[1]))
			or croak "IMUL can't store its result in a memory location";
		return $self->_autodetect_signature('imul', $_[1], $_[0]);
	}
	return $self->_autodetect_signature('imul', undef, @_);
}

sub mul64_reg { $_[0]->_append_op64_regnum_reg(8, 0xF7, 4, $_[1]) }
sub mul32_reg { $_[0]->_append_op32_regnum_reg(0xF7, 4, $_[1]) }
sub mul16_reg { $_[0]->_append_op16_regnum_reg(0xF7, 4, $_[1]) }
sub mul8_reg  { $_[0]->_append_op8_regnum_reg (0xF6, 4, $_[1]) }

sub mul64_mem { $_[0]->_append_op_reg_mem(undef, 8, 0xF7, 4, $_[1]) }
sub mul32_mem { $_[0]->_append_op_reg_mem(undef, 0, 0xF7, 4, $_[1]) }
sub mul16_mem { $_[0]->_append_op_reg_mem("\x66",0, 0xF7, 4, $_[1]) }
sub mul8_mem  { $_[0]->_append_op_reg_mem(undef, 0, 0xF6, 4, $_[1]) }

*mul64_dxax_reg= *mul64_reg;
*mul32_dxax_reg= *mul32_reg;
*mul16_dxax_reg= *mul16_reg;
*mul8_ax_reg=    *mul8_reg;

sub imul64_reg { $_[0]->_append_op64_regnum_reg(8, 0xF7, 5, $_[1]) }
sub imul32_reg { $_[0]->_append_op32_regnum_reg(0xF7, 5, $_[1]) }
sub imul16_reg { $_[0]->_append_op16_regnum_reg(0xF7, 5, $_[1]) }
sub imul8_reg  { $_[0]->_append_op8_regnum_reg (0xF6, 5, $_[1]) }

sub imul64_mem { $_[0]->_append_op_reg_mem(undef, 8, 0xF7, 5, $_[1]) }
sub imul32_mem { $_[0]->_append_op_reg_mem(undef, 0, 0xF7, 5, $_[1]) }
sub imul16_mem { $_[0]->_append_op_reg_mem("\x66",0, 0xF7, 5, $_[1]) }
sub imul8_mem  { $_[0]->_append_op_reg_mem(undef, 0, 0xF6, 5, $_[1]) }

sub imul64_reg_reg { $_[0]->_append_imul_reg_reg(64, \%regnum64, $_[1], $_[2]) }
sub imul32_reg_reg { $_[0]->_append_imul_reg_reg(32, \%regnum32, $_[1], $_[2]) }
sub imul16_reg_reg { $_[0]->_append_imul_reg_reg(16, \%regnum16, $_[1], $_[2]) }

sub imul64_reg_mem { $_[0]->_append_op64_reg_mem(8, 0x0FAF, $_[1], $_[2]) }
sub imul32_reg_mem { $_[0]->_append_op32_reg_mem(0, 0x0FAF, $_[1], $_[2]) }
sub imul16_reg_mem { $_[0]->_append_op16_reg_mem(0, 0x0FAF, $_[1], $_[2]) }

sub imul64_reg_reg_imm { $_[0]->_append_imul_reg_reg(64, \%regnum64, $_[1], $_[2], $_[3]) }
sub imul32_reg_reg_imm { $_[0]->_append_imul_reg_reg(32, \%regnum32, $_[1], $_[2], $_[3]) }
sub imul16_reg_reg_imm { $_[0]->_append_imul_reg_reg(16, \%regnum16, $_[1], $_[2], $_[3]) }

sub imul64_reg_mem_imm { $_[0]->_append_imul_reg_mem_imm(64, \%regnum64, $_[1], $_[2], $_[3]) }
sub imul32_reg_mem_imm { $_[0]->_append_imul_reg_mem_imm(32, \%regnum32, $_[1], $_[2], $_[3]) }
sub imul16_reg_mem_imm { $_[0]->_append_imul_reg_mem_imm(16, \%regnum16, $_[1], $_[2], $_[3]) }

# The two and three-operand forms of IMUL.  With an immediate, the opcode is 6B for a
# sign-extended 8-bit immediate or 69 for a full-size one; without, it is 0F AF.
sub _append_imul_reg_reg {
	my ($self, $bits, $regnum, $dst, $src, $immed)= @_;
	$dst= $regnum->{$dst} // croak("$dst is not a $bits-bit register");
	$src= $regnum->{$src} // croak("$src is not a $bits-bit register");
	return $self->_append_possible_unknown('_encode_imul_reg_reg', [ $bits, $dst, $src, $immed ], 3, 8)
		if @_ > 5;
	$self->{_buf} .= $self->_encode_imul_reg_reg($bits, $dst, $src);
	$self;
}

sub _encode_imul_reg_reg {
	my ($self, $bits, $dst, $src, $immed)= @_;
	my $rex= ($bits == 64? 8 : 0) | (($dst & 8) >> 1) | (($src & 8) >> 3);
	my $modrm= 0xC0 | (($dst & 7) << 3) | ($src & 7);
	my $prefix= ($bits == 16? "\x66" : '') . ($rex? pack('C', 0x40 | $rex) : '');
	return $prefix . pack('CCC', 0x0F, 0xAF, $modrm)
		unless defined $immed;
	my ($opcode, $immed_bytes)= _imul_immed($bits, $immed);
	return $prefix . pack('CC', $opcode, $modrm) . $immed_bytes;
}

sub _append_imul_reg_mem_imm {
	my ($self, $bits, $regnum, $dst, $mem, $immed)= @_;
	$dst= $regnum->{$dst} // croak("$dst is not a $bits-bit register");
	my ($base_reg, $disp, $index_reg, $scale)= @$mem;
	$base_reg= ($regnum64{$base_reg} // croak "$base_reg is not a 64-bit register")
		if defined $base_reg;
	$index_reg= ($regnum64{$index_reg} // croak "$index_reg is not a 64-bit register")
		if defined $index_reg;
	croak "RIP-relative address is not supported together with an immediate"
		if defined $base_reg && $base_reg == 0x845;
	$self->_append_possible_unknown('_encode_imul_reg_mem_imm',
		[ $bits, $dst, $base_reg, $disp, $index_reg, $scale, $immed ], [ 3, 6 ], 12);
}

sub _encode_imul_reg_mem_imm {
	my ($self, $bits, $dst, $base_reg, $disp, $index_reg, $scale, $immed)= @_;
	my ($opcode, $immed_bytes)= _imul_immed($bits, $immed);
	return ($bits == 16? "\x66" : '')
		. $self->_encode_op_reg_mem($bits == 64? 8 : 0, $opcode, $dst, $base_reg, $disp, $index_reg, $scale)
		. $immed_bytes;
}

# Returns the opcode and the encoded immediate for a three-operand IMUL
sub _imul_immed {
	my ($bits, $immed)= @_;
	$immed= _check_imm($immed, $bits == 64? 32 : $bits, $bits == 64);
	# An unsigned value with the top bit set is the same bits as a negative one, which may
	# then fit the 8-bit form
	$immed -= 4294967296 if $bits == 32 && $immed > 2147483647;
	$immed -= 65536      if $bits == 16 && $immed > 32767;
	return (0x6B, pack('c', $immed))
		if $immed >= -0x80 && $immed <= 0x7F;
	return (0x69, $bits == 16? pack('v', $immed & 0xFFFF) : pack('V', $immed));
}

=head2 sign extend

Various special-purpose sign extension instructions, mostly used to set up for DIV

=over

=item sign_extend_al_ax, cbw

=item sign_extend_ax_eax, cwde

=item sign_extend_eax_rax, cdqe

=item sign_extend_ax_dx, cwd

=item sign_extend_eax_edx, cdq

=item sign_extend_rax_rdx, cqo

=back

=cut

sub sign_extend_al_ax { $_[0]{_buf} .= "\x66\x98"; $_[0] }
*cbw= *sign_extend_al_ax;

sub sign_extend_ax_eax { $_[0]{_buf} .= "\x98"; $_[0] }
*cwde= *sign_extend_ax_eax;

sub sign_extend_eax_rax { $_[0]{_buf} .= "\x48\x98"; $_[0] }
*cdqe= *sign_extend_eax_rax;

sub sign_extend_ax_dx { $_[0]{_buf} .= "\x66\x99"; $_[0] }
*cwd= *sign_extend_ax_dx;

sub sign_extend_eax_edx { $_[0]{_buf} .= "\x99"; $_[0] }
*cdq= *sign_extend_eax_edx;

sub sign_extend_rax_rdx { $_[0]{_buf} .= "\x48\x99"; $_[0] }
*cqo= *sign_extend_rax_rdx;

=head2 flag modifiers

Each flag modifier takes an argument of 0 (clear), 1 (set), or -1 (invert).

=over

=item flag_carry($state), clc, cmc, stc

=back

=cut

my @_carry_flag_op= ( "\xF5", "\xF8", "\xF9" );
sub flag_carry { $_[0]{_buf} .= $_carry_flag_op[$_[1] + 1]; $_[0] }
sub clc { $_[0]{_buf} .= "\xF8"; $_[0] }
sub cmc { $_[0]{_buf} .= "\xF5"; $_[0] }
sub stc { $_[0]{_buf} .= "\xF9"; $_[0] }

=head2 PUSH

This only implements the 64-bit push instruction.  The generic C<push> assumes 64 bits for
a register or an immediate.  A L<memory location|/MEMORY LOCATIONS> has no implied size (the processor can
also push 16 bits), so C<$bits> must be given for one.

=over

=item C<push($operand, $bits)>

=item C<push64_reg>

=item C<push64_imm>

=item C<push64_mem>

=back

=cut

# This method has the same name as a perl builtin that this file uses.  Declaring it with a
# plain "sub" would make perl warn about every later use of the builtin, so it is defined
# when the body of this file runs, after the whole file has been compiled.  (An INIT block
# would also wait, but INIT blocks never run when the module is loaded at runtime.)
eval q|
	sub push {
		splice(@_, 2, 1, 64) if !defined $_[2] && ref $_[1] ne 'ARRAY';
		splice(@_,1,0,'push' ); &_autodetect_signature_1;
	}
	1
| or die $@;

sub push64_reg {
	my ($self, $reg)= @_;
	$reg= ($regnum64{$reg} // croak("$reg is not a 64-bit register"));
	$self->{_buf} .= ($reg&8)? pack('CC', 0x41, 0x50+($reg&7)) : pack('C', 0x50+($reg&7));
	$self;
}

sub push64_imm {
	my ($self, $imm)= @_;
	use integer;
	my $val= ref $imm? 0x7FFFFFFF : _check_imm($imm, 32, 1);
	$self->{_buf} .= (($val >> 7) == ($val >> 8))? pack('Cc', 0x6A, $val) : pack('CV', 0x68, $val);
	$self->_mark_unresolved(-4, encode => '_repack', bits => 32, signed => 1, value => $imm)
		if ref $imm;
	$self;
}

sub push64_mem { shift->_append_op_reg_mem(undef, 0, 0xFF, 6, shift) }

=head2 POP

=over

=item C<pop($operand, $bits)>

=item C<pop64_reg>

=item C<pop64_mem>

=back

=cut

# Defined at runtime for the same reason as "push", above.
eval q|
	sub pop { splice(@_,1,0,'pop' ); &_autodetect_signature_1; }
	1
| or die $@;

sub pop64_reg {
	my ($self, $reg)= @_;
	$reg= ($regnum64{$reg} // croak("$reg is not a 64-bit register"));
	$self->{_buf} .= ($reg&8)? pack('CC', 0x41, 0x58+($reg&7)) : pack('C', 0x58+($reg&7));
	$self;
}

sub pop64_mem { $_[0]->_append_op_reg_mem(undef, 0, 0x8F, 0, $_[1]) }

=head2 ENTER

  ->enter( $bytes_for_vars, $nesting_level )

bytes_for_vars is an unsigned 16-bit, and nesting_level is a value 0..31
(byte masked to 5 bits)

Both constants may be expressions.

=cut

sub enter {
	my ($self, $varspace, $nesting)= @_;
	$nesting //= 0;
	if (!ref $varspace && !ref $nesting) {
		$self->{_buf} .= pack('CvC', 0xC8, $varspace, $nesting);
	}
	else {
		$self->{_buf} .= pack('Cv', 0xC8, ref $varspace? 0 : $varspace);
		$self->_mark_unresolved(-2, encode => '_repack', bits => 16, value => $varspace)
			if ref $varspace;
		$self->{_buf} .= pack('C', ref $nesting? 0 : $nesting);
		$self->_mark_unresolved(-1, encode => '_repack', bits => 8, value => $nesting)
			if ref $nesting;
	}
	$self
}

=head2 LEAVE

Un-do an ENTER instruction.

=cut

sub leave { $_[0]{_buf} .= "\xC9"; $_[0] }

=head2 syscall

Syscall instruction, takes no arguments.  (params are stored in pre-defined registers)

=cut

sub syscall { $_[0]{_buf} .= "\x0F\x05"; $_[0] }

=head2 int3

Breakpoint: raise a debug trap.  This is the one-byte instruction that debuggers insert.

=head2 ud2

Raise an invalid-opcode exception.  Useful to mark code that must never be reached.

=head2 hlt

Halt the processor until the next interrupt.  This is a privileged instruction.

=head2 rdtsc

Read the time-stamp counter into EDX:EAX.

=head2 pushfq, popfq

Push RFLAGS onto the stack, or pop the top of the stack into RFLAGS.

=cut

sub int3   { $_[0]{_buf} .= "\xCC"; $_[0] }
sub ud2    { $_[0]{_buf} .= "\x0F\x0B"; $_[0] }
sub hlt    { $_[0]{_buf} .= "\xF4"; $_[0] }
sub rdtsc  { $_[0]{_buf} .= "\x0F\x31"; $_[0] }
sub pushfq { $_[0]{_buf} .= "\x9C"; $_[0] }
sub popfq  { $_[0]{_buf} .= "\x9D"; $_[0] }

=head1 STRING INSTRUCTIONS

  ->xor('RAX','RAX')      # Compare to 0
  ->mov('RCX', 42)        # Count
  ->lea('RDI', \@memaddr) # String
  ->cld                   # Iterate toward higher addresses
  ->repne->scas8;         # Iterate until [RDI] == "\0" or 42 bytes

=head2 rep

Repeat RCX times (used with L<lods|/lodsNN>, L<movs|/movsNN>, and L<stos|/stosNN>)

=head2 repe, repz

Repeat RCX times or until zero-flag becomes zero.  (used with L<cmps|/cmpsNN>, L<scas|/scasNN>)

=head2 repne, repnz

Repeat RCX times or until zero-flag becomes one. (used with L<cmps|/cmpsNN>, L<scas|/scasNN>)

=cut

sub rep { $_[0]{_buf} .= "\xF3"; $_[0] }
*repe= *repz= *rep;

sub repnz { $_[0]{_buf} .= "\xF2"; $_[0] }
*repne= *repnz;

=head2 flag_direction($bool_set)

Set (1) or clear (0) the direction flag.

=head2 std

Set the direction flag: string instructions then step toward the start of memory, decrementing
RSI and RDI.

=head2 cld

Clear the direction flag: string instructions then step toward the end of memory, incrementing
RSI and RDI.  This is the state that calling conventions expect on entry to a function.

=cut

my @_direction_flag_op= ( "\xFC", "\xFD" );
sub flag_direction { $_[0]{_buf} .= $_direction_flag_op[0+!!$_[1]]; $_[0] }
sub cld { $_[0]{_buf} .= "\xFC"; $_[0] }
sub std { $_[0]{_buf} .= "\xFD"; $_[0] }

=head2 movsNN

=over

=item movs64, movsq

=item movs32, movsd

=item movs16, movsw

=item movs8, movsb

=back

=cut

sub movs64 { $_[0]{_buf} .= "\x48\xA5"; $_[0] }
*movsq= *movs64;

sub movs32 { $_[0]{_buf} .= "\xA5"; $_[0] }
# movsd below dis-ambiguates

sub movs16 { $_[0]{_buf} .= "\x66\xA5"; $_[0] }
*movsw= *movs16;

sub movs8  { $_[0]{_buf} .= "\xA4"; $_[0] }
*movsb= *movs8;

=head2 cmpsNN

=over

=item cmps64, cmpsq

=item cmps32, cmpsd

=item cmps16, cmpsw

=item cmps8, cmpsb

=back

=cut

sub cmps64 { $_[0]{_buf}.= "\x48\xA7"; $_[0] }
*cmpsq= *cmps64;

sub cmps32 { $_[0]{_buf}.= "\xA7"; $_[0] }
*cmpsd= *cmps32;

sub cmps16 { $_[0]{_buf}.= "\x66\xA7"; $_[0] }
*cmpsw= *cmps16;

sub cmps8  { $_[0]{_buf}.= "\xA6"; $_[0] }
*cmpsb= *cmps8;

=head2 scasNN

=over

=item scas64, scasq

=item scas32, scasd

=item scas16, scasw

=item scas8, scasb

=back

=cut

sub scas64 { $_[0]{_buf} .= "\x48\xAF"; $_[0] }
*scasq= *scas64;

sub scas32 { $_[0]{_buf} .= "\xAF"; $_[0] }
*scasd= *scas32;

sub scas16 { $_[0]{_buf} .= "\x66\xAF"; $_[0] }
*scasw= *scas16;

sub scas8 { $_[0]{_buf} .= "\xAE"; $_[0] }
*scasb= *scas8;

=head2 stosNN

Store AL, AX, EAX, or RAX at [RDI], then step RDI.  With L</rep> this fills memory.

=over

=item stos64, stosq

=item stos32, stosd

=item stos16, stosw

=item stos8, stosb

=back

=cut

sub stos64 { $_[0]{_buf} .= "\x48\xAB"; $_[0] }
*stosq= *stos64;

sub stos32 { $_[0]{_buf} .= "\xAB"; $_[0] }
*stosd= *stos32;

sub stos16 { $_[0]{_buf} .= "\x66\xAB"; $_[0] }
*stosw= *stos16;

sub stos8  { $_[0]{_buf} .= "\xAA"; $_[0] }
*stosb= *stos8;

=head2 lodsNN

Load AL, AX, EAX, or RAX from [RSI], then step RSI.

=over

=item lods64, lodsq

=item lods32, lodsd

=item lods16, lodsw

=item lods8, lodsb

=back

=cut

sub lods64 { $_[0]{_buf} .= "\x48\xAD"; $_[0] }
*lodsq= *lods64;

sub lods32 { $_[0]{_buf} .= "\xAD"; $_[0] }
*lodsd= *lods32;

sub lods16 { $_[0]{_buf} .= "\x66\xAD"; $_[0] }
*lodsw= *lods16;

sub lods8  { $_[0]{_buf} .= "\xAC"; $_[0] }
*lodsb= *lods8;

=head1 SYNCHRONIZATION INSTRUCTIONS

These special-purpose instructions relate to strict ordering of memory operations, cache flushing,
or atomic operations useful for implementing semaphores.

=head2 lock

  ->lock->add64_mem_reg([ 'rbx' ], 'rax')

Prefix that makes the following instruction atomic.  It is only valid before an instruction
that both reads and writes a memory operand, such as ADD, SUB, AND, OR, XOR, INC, DEC, NOT,
or NEG with a memory destination.

=cut

sub lock { $_[0]{_buf} .= "\xF0"; $_[0] }

=head2 compare_exchangeNN, cmpxchg

=over

=item compare_exchange64

=item compare_exchange32

=item compare_exchange16

=item compare_exchange8

=back

TODO

=head2 mfence, lfence, sfence

Parameterless instructions for memory access serialization.
Forces memory operations before the fence to compete before memory operations after the fence.
Lfence affects load operations, sfence affects store operations, and mfence affects both.

=cut

sub mfence {
	$_[0]{_buf} .= "\x0F\xAE\xF0";
	$_[0];
}
sub lfence {
	$_[0]{_buf} .= "\x0F\xAE\xE8";
	$_[0];
}
sub sfence {
	$_[0]{_buf} .= "\x0F\xAE\xF8";
	$_[0];
}

=head1 SSE/AVX FLOATING POINT INSTRUCTIONS

=head2 movd

Copy 32-bit value to/from an xmm register; upper bits are cleared.  Cannot use xmm registers
for both src and dst. (use movss instead)

=over

=item movd_xreg_reg

=item movd_xreg_mem

=item movd_reg_xreg

=item movd_mem_xreg

=back

=head2 movq

Copy a 64-bit value to/from an xmm register; upper bits are cleared.

=over

=item movq_xreg_xreg

=item movq_xreg_mem

=item movq_mem_xreg

=item movq_xreg_reg

=item movq_reg_xreg

=back

=head2 movss

Copy a 32-bit value to/from an xmm register; upper bits are unaffected.

=over

=item movss_xreg_xreg

=item movss_xreg_mem

=item movss_mem_xreg

=back

=head2 movsd

Copy a 64-bit value to/from an xmm register; upper bits are unaffected.

=over

=item movsd_xreg_xreg

=item movsd_xreg_mem

=item movsd_mem_xreg

=back

=cut

sub movd { splice @_, 1, 0, 'movd'; &_autodetect_signature_2 }

sub movd_xreg_reg { $_[0]->_append_op128_xreg_reg("\x66", 0, 0x0F6E, $_[1], $_[2]) }
sub movd_xreg_mem { $_[0]->_append_op128_xreg_mem("\x66", 0, 0x0F6E, $_[1], $_[2]) }
sub movd_reg_xreg { $_[0]->_append_op128_xreg_reg("\x66", 0, 0x0F7E, $_[2], $_[1]) }
sub movd_mem_xreg { $_[0]->_append_op128_xreg_mem("\x66", 0, 0x0F7E, $_[2], $_[1]) }

sub movq { splice @_, 1, 0, 'movq'; &_autodetect_signature_2 }

sub movq_xreg_xreg { $_[0]->_append_op128_xreg_xreg("\xF3", 0, 0x0F7E, $_[1], $_[2]) }
sub movq_xreg_mem  { $_[0]->_append_op128_xreg_mem("\xF3", 0, 0x0F7E, $_[1], $_[2]) }
sub movq_mem_xreg  { $_[0]->_append_op128_xreg_mem("\x66", 0, 0x0FD6, $_[2], $_[1]) }
# These are documented in AMD manual as movd with REX.W=1, but nasm doesn't allow movd
# on qword operands, and does allow movq to move between xmm and normal registers.
sub movq_xreg_reg  { $_[0]->_append_op128_xreg_reg("\x66", 8, 0x0F6E, $_[1], $_[2]) }
sub movq_reg_xreg  { $_[0]->_append_op128_xreg_reg("\x66", 8, 0x0F7E, $_[2], $_[1]) }

sub movss { splice @_, 1, 0, 'movss'; &_autodetect_signature_2 }

sub movss_xreg_xreg { $_[0]->_append_op128_xreg_xreg("\xF3", 0, 0x0F10, $_[1], $_[2]) }
sub movss_xreg_mem  { $_[0]->_append_op128_xreg_mem("\xF3", 0, 0x0F10, $_[1], $_[2]) }
sub movss_mem_xreg  { $_[0]->_append_op128_xreg_mem("\xF3", 0, 0x0F11, $_[2], $_[1]) }

sub movsd {
	# Disambiguate "rep movsd" instruction
	goto \&movs32 if @_ == 1;
	splice @_, 1, 0, 'movsd'; &_autodetect_signature_2
}

sub movsd_xreg_xreg { $_[0]->_append_op128_xreg_xreg("\xF2", 0, 0x0F10, $_[1], $_[2]) }
sub movsd_xreg_mem  { $_[0]->_append_op128_xreg_mem("\xF2", 0, 0x0F10, $_[1], $_[2]) }
sub movsd_mem_xreg  { $_[0]->_append_op128_xreg_mem("\xF2", 0, 0x0F11, $_[2], $_[1]) }

=head2 movaps, movups, movdqa, movdqu

Copy all 128 bits of an xmm register to or from another xmm register or a
L<memory location|/MEMORY LOCATIONS>.  C<movaps> and C<movdqa> require the memory address to be aligned to
16 bytes; C<movups> and C<movdqu> do not.  The "ps" forms are meant for floating point
data and the "dq" forms for integer data.

=over

=item C<movaps($dst, $src)>, C<movups(...)>, C<movdqa(...)>, C<movdqu(...)>

=item movaps_xreg_xreg, movups_xreg_xreg, movdqa_xreg_xreg, movdqu_xreg_xreg

=item movaps_xreg_mem, movups_xreg_mem, movdqa_xreg_mem, movdqu_xreg_mem

=item movaps_mem_xreg, movups_mem_xreg, movdqa_mem_xreg, movdqu_mem_xreg

=back

=cut

sub movaps { splice @_, 1, 0, 'movaps'; &_autodetect_signature_2 }
sub movups { splice @_, 1, 0, 'movups'; &_autodetect_signature_2 }
sub movdqa { splice @_, 1, 0, 'movdqa'; &_autodetect_signature_2 }
sub movdqu { splice @_, 1, 0, 'movdqu'; &_autodetect_signature_2 }

sub movaps_xreg_xreg { $_[0]->_append_op128_xreg_xreg('', 0, 0x0F28, $_[1], $_[2]) }
sub movaps_xreg_mem  { $_[0]->_append_op128_xreg_mem ('', 0, 0x0F28, $_[1], $_[2]) }
sub movaps_mem_xreg  { $_[0]->_append_op128_xreg_mem ('', 0, 0x0F29, $_[2], $_[1]) }

sub movups_xreg_xreg { $_[0]->_append_op128_xreg_xreg('', 0, 0x0F10, $_[1], $_[2]) }
sub movups_xreg_mem  { $_[0]->_append_op128_xreg_mem ('', 0, 0x0F10, $_[1], $_[2]) }
sub movups_mem_xreg  { $_[0]->_append_op128_xreg_mem ('', 0, 0x0F11, $_[2], $_[1]) }

sub movdqa_xreg_xreg { $_[0]->_append_op128_xreg_xreg("\x66", 0, 0x0F6F, $_[1], $_[2]) }
sub movdqa_xreg_mem  { $_[0]->_append_op128_xreg_mem ("\x66", 0, 0x0F6F, $_[1], $_[2]) }
sub movdqa_mem_xreg  { $_[0]->_append_op128_xreg_mem ("\x66", 0, 0x0F7F, $_[2], $_[1]) }

sub movdqu_xreg_xreg { $_[0]->_append_op128_xreg_xreg("\xF3", 0, 0x0F6F, $_[1], $_[2]) }
sub movdqu_xreg_mem  { $_[0]->_append_op128_xreg_mem ("\xF3", 0, 0x0F6F, $_[1], $_[2]) }
sub movdqu_mem_xreg  { $_[0]->_append_op128_xreg_mem ("\xF3", 0, 0x0F7F, $_[2], $_[1]) }

=head2 addss, addsd, subss, subsd, mulss, mulsd, divss, divsd

Scalar floating point arithmetic.  The "ss" instructions operate on the low 32 bits of an
xmm register as a single-precision float, and the "sd" instructions on the low 64 bits as a
double.  The first operand is the destination and the left-hand input; the second is an xmm
register or a L<memory location|/MEMORY LOCATIONS>.

=over

=item C<addss($xreg, $src)>, C<addsd>, C<subss>, C<subsd>, C<mulss>, C<mulsd>, C<divss>, C<divsd>

=item addss_xreg_xreg, addsd_xreg_xreg, subss_xreg_xreg, subsd_xreg_xreg, mulss_xreg_xreg, mulsd_xreg_xreg, divss_xreg_xreg, divsd_xreg_xreg

=item addss_xreg_mem, addsd_xreg_mem, subss_xreg_mem, subsd_xreg_mem, mulss_xreg_mem, mulsd_xreg_mem, divss_xreg_mem, divsd_xreg_mem

=back

=head2 sqrtss, sqrtsd

Store the square root of the second operand (an xmm register or L<memory location|/MEMORY LOCATIONS>) in the
first.

=over

=item C<sqrtss($xreg, $src)>, C<sqrtsd($xreg, $src)>

=item sqrtss_xreg_xreg, sqrtsd_xreg_xreg

=item sqrtss_xreg_mem, sqrtsd_xreg_mem

=back

=cut

sub addss { splice @_, 1, 0, 'addss'; &_autodetect_signature_2 }
sub addss_xreg_xreg { $_[0]->_append_op128_xreg_xreg("\xF3", 0, 0x0F58, $_[1], $_[2]) }
sub addss_xreg_mem  { $_[0]->_append_op128_xreg_mem ("\xF3", 0, 0x0F58, $_[1], $_[2]) }

sub addsd { splice @_, 1, 0, 'addsd'; &_autodetect_signature_2 }
sub addsd_xreg_xreg { $_[0]->_append_op128_xreg_xreg("\xF2", 0, 0x0F58, $_[1], $_[2]) }
sub addsd_xreg_mem  { $_[0]->_append_op128_xreg_mem ("\xF2", 0, 0x0F58, $_[1], $_[2]) }

sub subss { splice @_, 1, 0, 'subss'; &_autodetect_signature_2 }
sub subss_xreg_xreg { $_[0]->_append_op128_xreg_xreg("\xF3", 0, 0x0F5C, $_[1], $_[2]) }
sub subss_xreg_mem  { $_[0]->_append_op128_xreg_mem ("\xF3", 0, 0x0F5C, $_[1], $_[2]) }

sub subsd { splice @_, 1, 0, 'subsd'; &_autodetect_signature_2 }
sub subsd_xreg_xreg { $_[0]->_append_op128_xreg_xreg("\xF2", 0, 0x0F5C, $_[1], $_[2]) }
sub subsd_xreg_mem  { $_[0]->_append_op128_xreg_mem ("\xF2", 0, 0x0F5C, $_[1], $_[2]) }

sub mulss { splice @_, 1, 0, 'mulss'; &_autodetect_signature_2 }
sub mulss_xreg_xreg { $_[0]->_append_op128_xreg_xreg("\xF3", 0, 0x0F59, $_[1], $_[2]) }
sub mulss_xreg_mem  { $_[0]->_append_op128_xreg_mem ("\xF3", 0, 0x0F59, $_[1], $_[2]) }

sub mulsd { splice @_, 1, 0, 'mulsd'; &_autodetect_signature_2 }
sub mulsd_xreg_xreg { $_[0]->_append_op128_xreg_xreg("\xF2", 0, 0x0F59, $_[1], $_[2]) }
sub mulsd_xreg_mem  { $_[0]->_append_op128_xreg_mem ("\xF2", 0, 0x0F59, $_[1], $_[2]) }

sub divss { splice @_, 1, 0, 'divss'; &_autodetect_signature_2 }
sub divss_xreg_xreg { $_[0]->_append_op128_xreg_xreg("\xF3", 0, 0x0F5E, $_[1], $_[2]) }
sub divss_xreg_mem  { $_[0]->_append_op128_xreg_mem ("\xF3", 0, 0x0F5E, $_[1], $_[2]) }

sub divsd { splice @_, 1, 0, 'divsd'; &_autodetect_signature_2 }
sub divsd_xreg_xreg { $_[0]->_append_op128_xreg_xreg("\xF2", 0, 0x0F5E, $_[1], $_[2]) }
sub divsd_xreg_mem  { $_[0]->_append_op128_xreg_mem ("\xF2", 0, 0x0F5E, $_[1], $_[2]) }

sub sqrtss { splice @_, 1, 0, 'sqrtss'; &_autodetect_signature_2 }
sub sqrtss_xreg_xreg { $_[0]->_append_op128_xreg_xreg("\xF3", 0, 0x0F51, $_[1], $_[2]) }
sub sqrtss_xreg_mem  { $_[0]->_append_op128_xreg_mem ("\xF3", 0, 0x0F51, $_[1], $_[2]) }

sub sqrtsd { splice @_, 1, 0, 'sqrtsd'; &_autodetect_signature_2 }
sub sqrtsd_xreg_xreg { $_[0]->_append_op128_xreg_xreg("\xF2", 0, 0x0F51, $_[1], $_[2]) }
sub sqrtsd_xreg_mem  { $_[0]->_append_op128_xreg_mem ("\xF2", 0, 0x0F51, $_[1], $_[2]) }

=head2 ucomiss, ucomisd

Compare two floats (ss) or doubles (sd) and set the zero, parity, and carry flags, so that
the result can be tested with the unsigned conditional jumps (C<ja>, C<jae>, C<jb>, C<jbe>,
C<je>, C<jne>).  The parity flag is set when either value is NaN.

=over

=item C<ucomiss($xreg, $src)>, C<ucomisd($xreg, $src)>

=item ucomiss_xreg_xreg, ucomisd_xreg_xreg

=item ucomiss_xreg_mem, ucomisd_xreg_mem

=back

=cut

sub ucomiss { splice @_, 1, 0, 'ucomiss'; &_autodetect_signature_2 }
sub ucomiss_xreg_xreg { $_[0]->_append_op128_xreg_xreg('', 0, 0x0F2E, $_[1], $_[2]) }
sub ucomiss_xreg_mem  { $_[0]->_append_op128_xreg_mem ('', 0, 0x0F2E, $_[1], $_[2]) }

sub ucomisd { splice @_, 1, 0, 'ucomisd'; &_autodetect_signature_2 }
sub ucomisd_xreg_xreg { $_[0]->_append_op128_xreg_xreg("\x66", 0, 0x0F2E, $_[1], $_[2]) }
sub ucomisd_xreg_mem  { $_[0]->_append_op128_xreg_mem ("\x66", 0, 0x0F2E, $_[1], $_[2]) }

=head2 cvtsi2ss, cvtsi2sd

Convert a signed 32-bit or 64-bit integer to a float (ss) or double (sd) in an xmm register.
With a register source, the width is that of the register.  With a L<memory location|/MEMORY LOCATIONS>, the
width of the integer must be given, either in the method name or as the C<$bits> argument.

=over

=item C<cvtsi2ss($xreg, $src, $bits)>, C<cvtsi2sd($xreg, $src, $bits)>

=item cvtsi2ss_xreg_reg, cvtsi2sd_xreg_reg

=item cvtsi2ss32_xreg_mem, cvtsi2sd32_xreg_mem

=item cvtsi2ss64_xreg_mem, cvtsi2sd64_xreg_mem

=back

=cut

sub cvtsi2ss { splice @_, 1, 0, 'cvtsi2ss'; &_autodetect_signature_2 }
sub cvtsi2ss_xreg_reg   { $_[0]->_append_op128_xreg_reg("\xF3", 0, 0x0F2A, $_[1], $_[2]) }
sub cvtsi2ss32_xreg_mem { $_[0]->_append_op128_xreg_mem("\xF3", 0, 0x0F2A, $_[1], $_[2]) }
sub cvtsi2ss64_xreg_mem { $_[0]->_append_op128_xreg_mem("\xF3", 8, 0x0F2A, $_[1], $_[2]) }
sub cvtsi2ss_xreg_mem   { croak "cvtsi2ss from memory needs the width of the integer: use cvtsi2ss32_xreg_mem or cvtsi2ss64_xreg_mem, or pass 32 or 64 as \$bits" }

sub cvtsi2sd { splice @_, 1, 0, 'cvtsi2sd'; &_autodetect_signature_2 }
sub cvtsi2sd_xreg_reg   { $_[0]->_append_op128_xreg_reg("\xF2", 0, 0x0F2A, $_[1], $_[2]) }
sub cvtsi2sd32_xreg_mem { $_[0]->_append_op128_xreg_mem("\xF2", 0, 0x0F2A, $_[1], $_[2]) }
sub cvtsi2sd64_xreg_mem { $_[0]->_append_op128_xreg_mem("\xF2", 8, 0x0F2A, $_[1], $_[2]) }
sub cvtsi2sd_xreg_mem   { croak "cvtsi2sd from memory needs the width of the integer: use cvtsi2sd32_xreg_mem or cvtsi2sd64_xreg_mem, or pass 32 or 64 as \$bits" }

=head2 cvttss2si, cvttsd2si

Convert a float (ss) or double (sd) to a signed integer in a 32-bit or 64-bit general
register, truncating toward zero.  The source is an xmm register or a L<memory location|/MEMORY LOCATIONS>.

=over

=item C<cvttss2si($reg, $src)>, C<cvttsd2si($reg, $src)>

=item cvttss2si_reg_xreg, cvttsd2si_reg_xreg

=item cvttss2si_reg_mem, cvttsd2si_reg_mem

=back

=cut

sub cvttss2si { splice @_, 1, 0, 'cvttss2si'; &_autodetect_signature_2 }
sub cvttss2si_reg_xreg { $_[0]->_append_op128_reg_xreg("\xF3", 0, 0x0F2C, $_[1], $_[2]) }
sub cvttss2si_reg_mem  { $_[0]->_append_op128_reg_mem ("\xF3", 0, 0x0F2C, $_[1], $_[2]) }

sub cvttsd2si { splice @_, 1, 0, 'cvttsd2si'; &_autodetect_signature_2 }
sub cvttsd2si_reg_xreg { $_[0]->_append_op128_reg_xreg("\xF2", 0, 0x0F2C, $_[1], $_[2]) }
sub cvttsd2si_reg_mem  { $_[0]->_append_op128_reg_mem ("\xF2", 0, 0x0F2C, $_[1], $_[2]) }

=head2 cvtss2sd, cvtsd2ss

Convert a float to a double (C<cvtss2sd>) or a double to a float (C<cvtsd2ss>).

=over

=item C<cvtss2sd($xreg, $src)>, C<cvtsd2ss($xreg, $src)>

=item cvtss2sd_xreg_xreg, cvtsd2ss_xreg_xreg

=item cvtss2sd_xreg_mem, cvtsd2ss_xreg_mem

=back

=cut

sub cvtss2sd { splice @_, 1, 0, 'cvtss2sd'; &_autodetect_signature_2 }
sub cvtss2sd_xreg_xreg { $_[0]->_append_op128_xreg_xreg("\xF3", 0, 0x0F5A, $_[1], $_[2]) }
sub cvtss2sd_xreg_mem  { $_[0]->_append_op128_xreg_mem ("\xF3", 0, 0x0F5A, $_[1], $_[2]) }

sub cvtsd2ss { splice @_, 1, 0, 'cvtsd2ss'; &_autodetect_signature_2 }
sub cvtsd2ss_xreg_xreg { $_[0]->_append_op128_xreg_xreg("\xF2", 0, 0x0F5A, $_[1], $_[2]) }
sub cvtsd2ss_xreg_mem  { $_[0]->_append_op128_xreg_mem ("\xF2", 0, 0x0F5A, $_[1], $_[2]) }

=head2 xorps, pxor

Bitwise exclusive-or of all 128 bits.  The usual way to set an xmm register to zero is to
xor it with itself.  C<xorps> is meant for floating point data and C<pxor> for integer data.
A memory operand must be aligned to 16 bytes.

=over

=item C<xorps($xreg, $src)>, C<pxor($xreg, $src)>

=item xorps_xreg_xreg, pxor_xreg_xreg

=item xorps_xreg_mem, pxor_xreg_mem

=back

=cut

sub xorps { splice @_, 1, 0, 'xorps'; &_autodetect_signature_2 }
sub xorps_xreg_xreg { $_[0]->_append_op128_xreg_xreg('', 0, 0x0F57, $_[1], $_[2]) }
sub xorps_xreg_mem  { $_[0]->_append_op128_xreg_mem ('', 0, 0x0F57, $_[1], $_[2]) }

sub pxor { splice @_, 1, 0, 'pxor'; &_autodetect_signature_2 }
sub pxor_xreg_xreg { $_[0]->_append_op128_xreg_xreg("\x66", 0, 0x0FEF, $_[1], $_[2]) }
sub pxor_xreg_mem  { $_[0]->_append_op128_xreg_mem ("\x66", 0, 0x0FEF, $_[1], $_[2]) }

=head1 ENCODING x86_64 INSTRUCTIONS

The AMD64 Architecture Programmer's Manual is a somewhat tedious read, so here are my notes:

Typical 2-arg 64-bit instruction:
	REX ( AddrSize ) Opcode ModRM ( ScaleIndexBase ( Disp ) ) ( Immed )

	REX: use extended registers and/or 64-bit operand sizes.
		Not used for simple push/pop or handful of others
	REX = 0x40 + (W:1bit R:1bit X:1bit B:1bit)
		REX.W = "wide" (64-bit operand size when set)
		REX.R is 4th bit of ModRM.Reg
		REX.X is 4th bit of SIB.Index
		REX.B is 4th bit of ModRM.R/M or of SIB.Base or of ModRM.Reg depending on goofy rules
  
	ModRM: mode/registers flags
	ModRM = (Mod:2bit Reg:3bit R/M:3bit)
		ModRM.Mod indicates operands:
			11b means ( Reg, R/M-reg-value )
			00b means ( Reg, R/M-reg-addr ) unless second reg is SP/BP/R12/R13
			01b means ( Reg, R/M-reg-addr + 8-bit disp ) unless second reg is SP/R12
			10b means ( Reg, R/M-reg-addr + 32-bit disp ) unless second reg is SP/R12
			
			When accessing mem, R/M=100b means include the SIB byte for exotic addressing options
			In the 00b case, R/M=101b means use instruction pointer + 32-bit immed

	SIB: optional byte for wild and crazy memory addressing; activate with ModRM.R/M = 0100b
	SIB = (Scale:2bit Index:3bit Base:3bit)
		address is (index_register << scale) + base_register (+immed per the ModRM.Mod bits)
		* unless index_register = 0100b then no register is used.
			(i.e. RSP cannot be used as an index register )
		* unless base_register = _101b and ModRM.mod = 00 then no register is used.
			(i.e. [R{BP,13} + R?? * 2] must be written as [R{BP,13} + R?? * 2 + 0]

The methods that perform the encoding are not public, but are documented in the source for
anyone who wants to extend this module to handle additional instructions.

=cut

#=head2 _encode_op_reg_reg
#
#Encode standard instruction with REX prefix which refers only to registers.
#This skips all the memory addressing logic since it is only operating on registers,
#and always produces known-length encodings.
#
#=cut

sub _encode_op_reg_reg {
	my ($self, $rex, $opcode, $reg1, $reg2, $immed_pack, $immed)= @_;
	use integer;
	$rex |= (($reg1 & 8) >> 1) | (($reg2 & 8) >> 3);
	return $rex?
		(defined $immed?
			pack('CCC'.$immed_pack, 0x40|$rex, $opcode, 0xC0 | (($reg1 & 7) << 3) | ($reg2 & 7), $immed)
			: pack('CCC', 0x40|$rex, $opcode, 0xC0 | (($reg1 & 7) << 3) | ($reg2 & 7))
		)
		: (defined $immed?
			pack('CC'.$immed_pack, $opcode, 0xC0 | (($reg1 & 7) << 3) | ($reg2 & 7), $immed)
			: pack('CC', $opcode, 0xC0 | (($reg1 & 7) << 3) | ($reg2 & 7))
		);
}

sub _append_op64_reg_reg {
	my ($self, $opcode, $reg1, $reg2)= @_;
	$reg1= ($regnum64{$reg1} // croak("$reg1 is not a 64-bit register"));
	$reg2= ($regnum64{$reg2} // croak("$reg2 is not a 64-bit register"));
	$self->{_buf} .= $self->_encode_op_reg_reg(8, $opcode, $reg1, $reg2);
	$self;
}
sub _append_op64_regnum_reg {
	my ($self, $rex, $opcode, $regnum, $reg2)= @_;
	$reg2= ($regnum64{$reg2} // croak("$reg2 is not a 64-bit register"));
	$self->{_buf} .= $self->_encode_op_reg_reg($rex, $opcode, $regnum, $reg2);
	$self;
}
sub _append_op32_reg_reg {
	my ($self, $opcode, $reg1, $reg2)= @_;
	$reg1= ($regnum32{$reg1} // croak("$reg1 is not a 32-bit register"));
	$reg2= ($regnum32{$reg2} // croak("$reg2 is not a 32-bit register"));
	$self->{_buf} .= $self->_encode_op_reg_reg(0, $opcode, $reg1, $reg2);
	$self;
}
sub _append_op32_regnum_reg {
	my ($self, $opcode, $regnum, $reg2)= @_;
	$reg2= ($regnum32{$reg2} // croak("$reg2 is not a 32-bit register"));
	$self->{_buf} .= $self->_encode_op_reg_reg(0, $opcode, $regnum, $reg2);
	$self;
}
sub _append_op16_reg_reg {
	my ($self, $opcode, $reg1, $reg2)= @_;
	$reg1= ($regnum16{$reg1} // croak("$reg1 is not a 16-bit register"));
	$reg2= ($regnum16{$reg2} // croak("$reg2 is not a 16-bit register"));
	$self->{_buf} .= "\x66" . $self->_encode_op_reg_reg(0, $opcode, $reg1, $reg2);
	$self;
}
sub _append_op16_regnum_reg {
	my ($self, $opcode, $regnum, $reg2)= @_;
	$reg2= ($regnum16{$reg2} // croak("$reg2 is not a 16-bit register"));
	$self->{_buf} .= "\x66" . $self->_encode_op_reg_reg(0, $opcode, $regnum, $reg2);
	$self;
}
sub _append_op8_regnum_reg {
	_append_op8_reg_reg(@_, $_[2]);
}
sub _append_op8_reg_reg {
	my ($self, $opcode, $reg1, $reg2, $reg1num)= @_;
	$reg1num //= $regnum8{$reg1} // croak "$reg1 is not a valid 8-bit register";
	my $reg2num= $regnum8{$reg2} // croak "$reg2 is not a valid 8-bit register";
	# special case for the "high byte" registers.  They can't be used in an
	# instruction that uses the REX prefix.
	my $uses_high_byte= ($reg1num|$reg2num)&0x10;
	my $uses_extended_reg= ($reg1num|$reg2num)&0x20;
	my $mod_rm= 0xC0 | (($reg1num & 7) << 3) | ($reg2num & 7);
	if ($uses_extended_reg) {
		croak "Can't combine $reg1 with $reg2 in same instruction"
			if $uses_high_byte;
		$self->{_buf} .= pack('CCC', 0x40|(($reg1num & 8) >> 1) | (($reg2num & 8) >> 3), $opcode, $mod_rm)
	} else {
		$self->{_buf} .= pack('CC', $opcode, $mod_rm);
	}
	$self;
}

sub _append_op128_xreg_xreg {
	my ($self, $prefix, $rex, $opcode, $xreg1, $xreg2)= @_;
	$xreg1= $regnum128{$xreg1} // croak("$xreg1 is not a 128-bit register");
	$xreg2= $regnum128{$xreg2} // croak("$xreg2 is not a 128-bit register");
	$rex |= ($xreg1 & 8) >> 1 | ($xreg2 & 8) >> 3;
	my $modrm= 0xC0 | ($xreg1 & 7) << 3 | ($xreg2 & 7);
	$_[0]{_buf} .= !$rex? pack('a*CCC', $prefix, $opcode >> 8, $opcode & 0xFF, $modrm)
		: pack('a*CCCC', $prefix, 0x40|$rex, $opcode >> 8, $opcode & 0xFF, $modrm);
	$_[0]
}

sub _append_op128_xreg_reg {
	my ($self, $prefix, $rex, $opcode, $xreg, $reg)= @_;
	$xreg= $regnum128{$xreg} // croak("$xreg is not a 128-bit register");
	if (defined(my $regid= $regnum64{$reg})) {
		$rex |= 8;
		$reg= $regid;
	} elsif (defined($regid= $regnum32{$reg})) {
		$reg= $regid;
	} else {
		croak("$reg is not a 32 or 64-bit register");
	}
	$rex |= ($xreg & 8) >> 1 | ($reg & 8) >> 3;
	my $modrm= 0xC0 | ($xreg & 7) << 3 | ($reg & 7);
	$_[0]{_buf} .= !$rex? pack('a*CCC', $prefix, $opcode >> 8, $opcode & 0xFF, $modrm)
		: pack('a*CCCC', $prefix, 0x40|$rex, $opcode >> 8, $opcode & 0xFF, $modrm);
	$_[0]
}

# Same as _append_op128_xreg_reg, but with the general register as the destination: it goes
# in ModRM.reg and the xmm register in ModRM.r/m.
sub _append_op128_reg_xreg {
	my ($self, $prefix, $rex, $opcode, $reg, $xreg)= @_;
	$xreg= $regnum128{$xreg} // croak("$xreg is not a 128-bit register");
	if (defined(my $regid= $regnum64{$reg})) {
		$rex |= 8;
		$reg= $regid;
	} elsif (defined($regid= $regnum32{$reg})) {
		$reg= $regid;
	} else {
		croak("$reg is not a 32 or 64-bit register");
	}
	$rex |= ($reg & 8) >> 1 | ($xreg & 8) >> 3;
	my $modrm= 0xC0 | ($reg & 7) << 3 | ($xreg & 7);
	$_[0]{_buf} .= !$rex? pack('a*CCC', $prefix, $opcode >> 8, $opcode & 0xFF, $modrm)
		: pack('a*CCCC', $prefix, 0x40|$rex, $opcode >> 8, $opcode & 0xFF, $modrm);
	$_[0]
}

# SSE instruction whose destination is a 32-bit or 64-bit general register and whose source
# is a memory operand.
sub _append_op128_reg_mem {
	my ($self, $prefix, $rex, $opcode, $reg, $mem)= @_;
	if (defined(my $regid= $regnum64{$reg})) {
		$rex |= 8;
		$reg= $regid;
	} elsif (defined($regid= $regnum32{$reg})) {
		$reg= $regid;
	} else {
		croak("$reg is not a 32 or 64-bit register");
	}
	$self->_append_op_reg_mem($prefix, $rex, $opcode, $reg, $mem);
}

#=head2 _append_op##_reg_mem
#
#Encode standard ##-bit instruction with REX prefix which addresses memory for one of its operands.
#The encoded length might not be resolved until later if an unknown displacement value was given.
#
#=cut

sub _append_op128_xreg_mem {
	my ($self, $prefix, $rex, $opcode, $reg, $mem)= @_;
	$reg= $regnum128{$reg} // croak "$reg is not a valid 128-bit register";
	$self->_append_op_reg_mem($prefix, $rex, $opcode, $reg, $mem);
}

sub _append_op64_reg_mem {
	my ($self, $rex, $opcode, $reg, $mem)= @_;
	$reg= $regnum64{$reg} // croak "$reg is not a valid 64-bit register"
		if defined $reg;
	$self->_append_op_reg_mem(undef, $rex, $opcode, $reg, $mem);
}

sub _append_op32_reg_mem {
	my ($self, $rex, $opcode, $reg, $mem)= @_;
	$reg= $regnum32{$reg} // croak "$reg is not a valid 32-bit register"
		if defined $reg;
	$self->_append_op_reg_mem(undef, $rex, $opcode, $reg, $mem);
}

sub _append_op16_reg_mem {
	my ($self, $rex, $opcode, $reg, $mem)= @_;
	$reg= $regnum16{$reg} // croak "$reg is not a valid 16-bit register"
		if defined $reg;
	$self->_append_op_reg_mem("\x66", $rex, $opcode, $reg, $mem);
}

sub _append_op8_reg_mem {
	my ($self, $rex, $opcode, $reg, $mem)= @_;
	my $regnum= $regnum8{$reg} // croak "$reg is not a valid 8-bit register";
	# special case for needing REX byte for SPL, BPL, DIL, and SIL
	$rex |= 0x40 if $regnum & 0x20;
	# special case for the "high byte" registers
	if ($regnum & 0x10) {
		my ($base_reg, $disp, $index_reg, $scale)= @$mem;
		croak "Cannot use $reg in instruction with REX prefix"
			if $rex || (($regnum64{$base_reg//''}//0) & 8) || (($regnum64{$index_reg//''}//0) & 8);
	}	
	$self->_append_op_reg_mem(undef, $rex, $opcode, $regnum, $mem);
}

sub _append_op_reg_mem {
	my ($self, $prefix, $rex, $opcode, $regnum, $mem)= @_;
	my ($base_reg, $disp, $index_reg, $scale)= @$mem;
	$index_reg= $regnum64{$index_reg} // croak "$index_reg is not a valid 64-bit register"
		if defined $index_reg;
	my $rip;
	if (defined $base_reg) {
		$base_reg= $regnum64{$base_reg} // croak "$base_reg is not a valid 64-bit register";
		if (($base_reg & 0x40) && ref $disp) { # RIP-relative
			# A reference to a variable names the label indirectly: the variable may hold
			# a label object (the reference is then a REF), a label name, or undef, in
			# which case it receives a new label.
			$disp= ref $$disp? $$disp : defined $$disp? $self->get_label($$disp) : ($$disp= $self->get_label)
				if ref $disp eq 'SCALAR' || ref $disp eq 'REF';
			$rip= $self->get_label;
			# The displacement may also be "label + constant"
			my ($target, $constant)= ($disp, 0);
			if (ref($disp)->isa('CPU::x86_64::InstructionWriter::Difference')) {
				defined $disp->minus_label
					and croak "RIP-relative address can't be the difference of two labels";
				($target, $constant)= ($disp->label, $disp->constant);
			}
			$disp= CPU::x86_64::InstructionWriter::RipRelative->new(
				label => $target, rip => $rip, constant => $constant
			);
		}
	}
	$self->{_buf} .= $prefix if defined $prefix;
	$self->_append_possible_unknown('_encode_op_reg_mem', [$rex, $opcode, $regnum, $base_reg, $disp, $index_reg, $scale], 4, 7);
	$self->label($rip) if defined $rip;
	$self;
}

#=head2 _append_op##_const_to_mem
#
#Encode standard ##-bit instruction with REX prefix which operates on a constant and then
#writes to a memory location.
#
#=cut

sub _append_op8_const_to_mem {
	my ($self, $opcode, $opreg, $value, $mem)= @_;
	my ($base_reg, $disp, $index_reg, $scale)= @$mem;
	$base_reg= ($regnum64{$base_reg} // croak "$base_reg is not a 64-bit register")
		if defined $base_reg;
	$index_reg= ($regnum64{$index_reg} // croak "$index_reg is not a 64-bit register")
		if defined $index_reg;
	$self->_append_possible_unknown('_encode_op_mem_imm', [ 8, 0, $opcode, $opreg, $base_reg, $disp, $index_reg, $scale, 'C', $value ], [ 5, 9 ], defined $disp? 16:12);
}
sub _append_op16_const_to_mem {
	my ($self, $opcode, $opreg, $value, $mem)= @_;
	my ($base_reg, $disp, $index_reg, $scale)= @$mem;
	$base_reg= ($regnum64{$base_reg} // croak "$base_reg is not a 64-bit register")
		if defined $base_reg;
	$index_reg= ($regnum64{$index_reg} // croak "$index_reg is not a 64-bit register")
		if defined $index_reg;
	$self->{_buf} .= "\x66";
	$self->_append_possible_unknown('_encode_op_mem_imm', [ 16, 0, $opcode, $opreg, $base_reg, $disp, $index_reg, $scale, 'v', $value ], [ 5, 9 ], defined $disp? 16:12);
}
sub _append_op32_const_to_mem {
	my ($self, $opcode, $opreg, $value, $mem)= @_;
	my ($base_reg, $disp, $index_reg, $scale)= @$mem;
	$base_reg= ($regnum64{$base_reg} // croak "$base_reg is not a 64-bit register")
		if defined $base_reg;
	$index_reg= ($regnum64{$index_reg} // croak "$index_reg is not a 64-bit register")
		if defined $index_reg;
	$self->_append_possible_unknown('_encode_op_mem_imm', [ 32, 0, $opcode, $opreg, $base_reg, $disp, $index_reg, $scale, 'V', $value ], [ 5, 9 ], defined $disp? 16:12);
}
sub _append_op64_const_to_mem {
	my ($self, $opcode, $opreg, $value, $mem)= @_;
	my ($base_reg, $disp, $index_reg, $scale)= @$mem;
	$base_reg= ($regnum64{$base_reg} // croak "$base_reg is not a 64-bit register")
		if defined $base_reg;
	$index_reg= ($regnum64{$index_reg} // croak "$index_reg is not a 64-bit register")
		if defined $index_reg;
	$self->_append_possible_unknown('_encode_op_mem_imm', [ 64, 8, $opcode, $opreg, $base_reg, $disp, $index_reg, $scale, 'V', $value ], [ 5, 9 ], defined $disp? 16:12);
}

# Same as _encode_op_reg_mem, for an instruction that stores an immediate of $bits bits.
# The immediate is checked here, at encoding time, because it may not be known earlier.
sub _encode_op_mem_imm {
	my ($self, $bits, @args)= @_; # $rex, $opcode, $reg, $base_reg, $disp, $index_reg, $scale, $immed_pack, $immed
	if ($bits == 64) {
		$args[8]= _check_imm($args[8], 32, 1);
	} else {
		$args[8]= _check_imm($args[8], $bits);
		$args[8] &= $bits == 8? 0xFF : 0xFFFF
			if $bits < 32;
	}
	$self->_encode_op_reg_mem(@args);
}

# scale values for the SIB byte
my %SIB_scale= (
	1 => 0x00,
	2 => 0x40,
	4 => 0x80,
	8 => 0xC0
);

sub _encode_op_reg_mem {
	my ($self, $rex, $opcode, $reg, $base_reg, $disp, $index_reg, $scale, $immed_pack, $immed)= @_;
	use integer;
	$rex |= ($reg & 8) >> 1;
	# convert opcode number to byte string
	$opcode= $opcode <= 0xFF? pack('C', $opcode) : pack('CC', $opcode >> 8, $opcode & 0xFF);
	my $tail;
	if (defined $base_reg) {
		if ($base_reg == 0x845) {
			defined $disp or croak "RIP-relative address requires displacement";
			defined $scale || defined $immed and croak "RIP-relative address cannot have scale or immediate-value";
			return $rex? pack('Ca*CV', ($rex|0x40), $opcode, (($reg & 7) << 3)|5, $disp)
				: pack('a*CV', $opcode, (($reg & 7) << 3)|5, $disp);
		}
		$rex |= ($base_reg & 8) >> 3;
		
		# RBP,R13 always gets mod_rm displacement to differentiate from Null base register
		my ($mod_rm, $suffix)= !$disp? ( ($base_reg&7) == 5? (0x40, "\0") : (0x00, '') )
			: (($disp >>  7) == ($disp >>  8))? (0x40, pack('c', $disp))
			: (($disp >> 31) == ($disp >> 31 >> 1))? (0x80, pack('V', $disp))
			: croak "address displacement out of range: $disp";
		
		if (defined $index_reg) {
			my $scale= $SIB_scale{$scale // 1} // croak "invalid index multiplier $scale";
			$index_reg != 4 or croak "RSP cannot be used as index register";
			$rex |= ($index_reg & 8) >> 2;
			$tail= pack('CCa*', $mod_rm | (($reg & 7) << 3) | 4, $scale | (($index_reg & 7) << 3) | ($base_reg & 7), $suffix);
		}
		# RSP,R12 always gets a SIB byte
		elsif (($base_reg&7) == 4) {
			$tail= pack('CCa*', $mod_rm | (($reg & 7) << 3) | 4, 0x24, $suffix);
		}
		else {
			# Null index register is encoded as RSP
			$tail= pack('Ca*', $mod_rm | (($reg & 7) << 3) | ($base_reg & 7), $suffix);
		}
	} else {
		# Null base register is encoded as RBP + 32bit displacement
		
		(($disp >> 31) == ($disp >> 31 >> 1))
			or croak "address displacement out of range: $disp";
		
		if (defined $index_reg) {
			my $scale= $SIB_scale{$scale // 1} // croak "invalid index multiplier $scale";
			croak "RSP cannot be used as index register"
				if ($index_reg & 0xF) == 4;
			$rex |= ($index_reg & 8) >> 2;
			$tail= pack('CCV', (($reg & 7) << 3) | 4, $scale | (($index_reg & 7) << 3) | 5, $disp);
		}
		else {
			# Null index register is encoded as RSP
			$tail= pack('CCV', (($reg & 7) << 3) | 4, 0x25, $disp);
		}
	}
	$tail .= pack($immed_pack, $immed)
		if defined $immed;
	
	return $rex?
		pack('Ca*a*', ($rex|0x40), $opcode, $tail)
		: $opcode . $tail;
}

#=head2 _append_mathopNN_const
#
#This is so bizarre I don't even know where to start.  Most "math-like" instructions have an opcode
#for an immediate the size of the register (except 64-bit which only gets a 32-bit immediate), an
#opcode for an 8-bit immediate, and another opcode specifically for the AX register which is a byte
#shorter than the normal, which is the only redeeming reason to bother using it.
#Also, there is a constant stored in the 3 bits of the unused register in the ModRM byte which acts
#as an extension of the opcode.
#
#These 4 methods are the generic implementation for encoding this mess.
#Each implementation also handles the possibility that the immediate value is an unknown variable
#resolved while the instructions are assembled.
#
#=over
#
#=item C<_append_mathop64_const($opcodeAX32, $opcode8, $opcode32, $opcode_reg, $reg, $immed)>
#
#This one is annoying because it only gets a sign-extended 32-bit value, so you actually only get
#31 bits of an immediate value for a 64-bit instruction.
#
#=cut

sub _append_mathop64_const {
	my ($self, @args)= @_; # $opcodeAX32, $opcode8, $opcode32, $opcode_reg, $reg, $immed
	$args[4]= $regnum64{$args[4]} // croak("$args[4] is not a 64-bit register");
	$self->_append_possible_unknown('_encode_mathop64_imm', \@args, 5, 7);
}
sub _encode_mathop64_imm {
	my ($self, $opcodeAX32, $opcode8, $opcode32, $opcode_reg, $reg, $value)= @_;
	use integer;
	my $rex= 0x48 | (($reg & 8)>>3);
	defined $opcode8 && (($value >> 7) == ($value >> 8))?
		pack('CCCc', $rex, $opcode8, 0xC0 | ($opcode_reg << 3) | ($reg & 7), $value)
	: (($value >> 31) == ($value >> 31 >> 1))? (
		# Ops on AX get encoded as a special instruction
		($reg&0xF)? pack('CCCV', $rex, $opcode32, 0xC0 | ($opcode_reg << 3) | ($reg & 7), $value)
			      : pack('CCV', $rex, $opcodeAX32, $value)
	)
	# 64-bit only supports 32-bit sign-extend immediate
	: croak "$value is wider than 32-bit";
}

#=item C<_append_mathop32_const($opcodeAX32, $opcode8, $opcode32, $opcode_reg, $reg, $immed)>
#
#=cut

sub _append_mathop32_const {
	my ($self, @args)= @_; # $opcodeAX32, $opcode8, $opcode32, $opcode_reg, $reg, $immed
	$args[4]= $regnum32{$args[4]} // croak("$args[4] is not a 32-bit register");
	$self->_append_possible_unknown('_encode_mathop32_imm', \@args, 5, 7);
}
sub _encode_mathop32_imm {
	my ($self, $opcodeAX32, $opcode8, $opcode32, $opcode_reg, $reg, $value)= @_;
	use integer;
	my $rex= (($reg & 8)>>3);
	defined $opcode8 && (($value >> 7) == ($value >> 8) or ($value >> 8 == 0xFFFFFF))?
		(	$rex? pack('CCCC', 0x40|$rex, $opcode8, 0xC0 | ($opcode_reg << 3) | ($reg & 7), $value&0xFF)
				: pack('CCC', $opcode8, 0xC0 | ($opcode_reg << 3) | ($reg & 7), $value&0xFF)
		)
		: (($value >> 31 >> 1) == ($value >> 31 >> 2))? (
			# Ops on AX get encoded as a special instruction
			$rex? pack('CCCV', 0x40|$rex, $opcode32, 0xC0 | ($opcode_reg << 3) | ($reg & 7), $value)
			: ($reg&0xF)? pack('CCV', $opcode32, 0xC0 | ($opcode_reg << 3) | ($reg & 7), $value)
			: pack('CV', $opcodeAX32, $value)
		)
		: croak "$value is wider than 32-bit";
}

#=item C<_append_mathop16_const($opcodeAX16, $opcode8, $opcode16, $opcode_reg, $reg, $immed)>
#
#=cut

sub _append_mathop16_const {
	my ($self, @args)= @_; # $opcodeAX16, $opcode8, $opcode16, $opcode_reg, $reg, $immed
	$args[4]= $regnum16{$args[4]} // croak("$args[4] is not a 16-bit register");
	$self->_append_possible_unknown('_encode_mathop16_imm', \@args, 5, 8);
}
sub _encode_mathop16_imm {
	my ($self, $opcodeAX16, $opcode8, $opcode16, $opcode_reg, $reg, $value)= @_;
	use integer;
	my $rex= (($reg & 8)>>3);
	defined $opcode8 && (($value >> 7) == ($value >> 8) or ($value >> 8 == 0xFF))?
		(	$rex? pack('CCCCC', 0x66, 0x40|$rex, $opcode8, 0xC0 | ($opcode_reg << 3) | ($reg & 7), $value&0xFF)
				: pack('CCCC', 0x66, $opcode8, 0xC0 | ($opcode_reg << 3) | ($reg & 7), $value&0xFF)
		)
		: (($value >> 16) == ($value >> 17))? (
			# Ops on AX get encoded as a special instruction
			$rex? pack('CCCCv', 0x66, 0x40|$rex, $opcode16, 0xC0 | ($opcode_reg << 3) | ($reg & 7), $value&0xFFFF)
			: ($reg&0xF)? pack('CCCv', 0x66, $opcode16, 0xC0 | ($opcode_reg << 3) | ($reg & 7), $value&0xFFFF)
			: pack('CCv', 0x66, $opcodeAX16, $value)
		)
		: croak "$value is wider than 16-bit";
}

#=item C<_append_mathop8_const($opcodeAX8, $opcode8, $opcode_reg, $reg, $immed)>
#
#On the upside, this one only has one bit width, so the length of the instruction is known even if
#the immediate value isn't.
#
#However, we also have to handle the case where "dil", "sil", etc need a REX prefix but AH, BH, etc
#can't have one.
#
#=back
#
#=cut

sub _append_mathop8_const {
	my ($self, $opcodeAX8, $opcode8, $opcode_reg, $reg, $immed)= @_;
	use integer;
	$reg= $regnum8{$reg} // croak("$reg is not a 8-bit register");
	my $value= ref $immed? 0x00 : $immed;
	(($value >> 8) == ($value >> 9)) or croak "$value is wider than 8 bits";
	if ($reg & 0x10) {
		$self->{_buf} .= pack('CCC', $opcode8, 0xC0 | ($opcode_reg<<3) | ($reg & 7), $value&0xFF);
	} elsif (!($reg&0xF)) {
		$self->{_buf} .= pack('CC', $opcodeAX8, $value&0xFF);
	} elsif ($reg & 0x20) {
		$self->{_buf} .= pack('CCCC', 0x40|(($reg & 8)>>3), $opcode8, 0xC0 | ($opcode_reg << 3) | ($reg & 7), $value&0xFF);
	} else {
		$self->{_buf} .= pack('CCC', $opcode8, 0xC0 | ($opcode_reg << 3) | ($reg & 7), $value&0xFF);
	}
	$self->_mark_unresolved(-1, encode => '_repack', bits => 8, value => $immed)
		if ref $immed;
	$self;
}

sub _append_mathop64_const_to_mem {
	my ($self, $opcode8, $opcode32, $opcode_reg, $value, $mem)= @_;
	my ($base_reg, $disp, $index_reg, $scale)= @$mem;
	$base_reg= ($regnum64{$base_reg} // croak "$base_reg is not a 64-bit register")
		if defined $base_reg;
	$index_reg= ($regnum64{$index_reg} // croak "$index_reg is not a 64-bit register")
		if defined $index_reg;
	$self->_append_possible_unknown('_encode_mathop64_mem_immed', [ $opcode8, $opcode32, $opcode_reg, $value, $base_reg, $disp, $index_reg, $scale ], [ 3, 5 ], defined $disp? 9:12);
}
sub _encode_mathop64_mem_immed {
	my ($self, $opcode8, $opcode32, $opcode_reg, $value, $base_reg, $disp, $index_reg, $scale)= @_;
	use integer;
	defined $opcode8 && (($value >> 7) == ($value >> 8))?
		$self->_encode_op_reg_mem(8, $opcode8, $opcode_reg, $base_reg, $disp, $index_reg, $scale, 'C', $value&0xFF)
	: (($value >> 31) == ($value >> 31 >> 1))?
		$self->_encode_op_reg_mem(8, $opcode32, $opcode_reg, $base_reg, $disp, $index_reg, $scale, 'V', $value&0xFFFFFFFF)
	: croak "$value is wider than 31-bit";
}

sub _append_mathop32_const_to_mem {
	my ($self, $opcode8, $opcode32, $opcode_reg, $value, $mem)= @_;
	my ($base_reg, $disp, $index_reg, $scale)= @$mem;
	$base_reg= ($regnum64{$base_reg} // croak "$base_reg is not a 64-bit register")
		if defined $base_reg;
	$index_reg= ($regnum64{$index_reg} // croak "$index_reg is not a 64-bit register")
		if defined $index_reg;
	$self->_append_possible_unknown('_encode_mathop32_mem_immed', [ $opcode8, $opcode32, $opcode_reg, $value, $base_reg, $disp, $index_reg, $scale ], [ 3, 5 ], defined $disp? 12:8);
}
sub _encode_mathop32_mem_immed {
	my ($self, $opcode8, $opcode32, $opcode_reg, $value, $base_reg, $disp, $index_reg, $scale)= @_;
	use integer;
	defined $opcode8 && (($value >> 7) == ($value >> 8) or ($value >> 8 == 0xFFFFFF))?
		$self->_encode_op_reg_mem(0, $opcode8, $opcode_reg, $base_reg, $disp, $index_reg, $scale).pack('C',$value&0xFF)
	: (($value >> 30 >> 2) == ($value >> 30 >> 3))?
		$self->_encode_op_reg_mem(0, $opcode32, $opcode_reg, $base_reg, $disp, $index_reg, $scale).pack('V', $value&0xFFFFFFFF)
	: croak "$value is wider than 32-bit";
}

sub _append_mathop16_const_to_mem {
	my ($self, $opcode8, $opcode16, $opcode_reg, $value, $mem)= @_;
	my ($base_reg, $disp, $index_reg, $scale)= @$mem;
	$base_reg= ($regnum64{$base_reg} // croak "$base_reg is not a 64-bit register")
		if defined $base_reg;
	$index_reg= ($regnum64{$index_reg} // croak "$index_reg is not a 64-bit register")
		if defined $index_reg;
	$self->{_buf} .= "\x66";
	$self->_append_possible_unknown('_encode_mathop16_mem_immed', [ $opcode8, $opcode16, $opcode_reg, $value, $base_reg, $disp, $index_reg, $scale ], [ 3, 5 ], defined $disp? 10:6);
}
sub _encode_mathop16_mem_immed {
	my ($self, $opcode8, $opcode16, $opcode_reg, $value, $base_reg, $disp, $index_reg, $scale)= @_;
	use integer;
	defined $opcode8 && (($value >> 7) == ($value >> 8) or ($value >> 8 == 0xFF))?
		$self->_encode_op_reg_mem(0, $opcode8, $opcode_reg, $base_reg, $disp, $index_reg, $scale).pack('C',$value&0xFF)
	: (($value >> 16) == ($value >> 17))?
		$self->_encode_op_reg_mem(0, $opcode16, $opcode_reg, $base_reg, $disp, $index_reg, $scale).pack('v', $value&0xFFFF)
	: croak "$value is wider than 16-bit";
}

sub _append_mathop8_const_to_mem {
	my ($self, $opcode8, $opcode_reg, $value, $mem)= @_;
	my ($base_reg, $disp, $index_reg, $scale)= @$mem;
	$base_reg= ($regnum64{$base_reg} // croak "$base_reg is not a 64-bit register")
		if defined $base_reg;
	$index_reg= ($regnum64{$index_reg} // croak "$index_reg is not a 64-bit register")
		if defined $index_reg;
	$self->_append_possible_unknown('_encode_mathop8_mem_immed', [ $opcode8, $opcode_reg, $value, $base_reg, $disp, $index_reg, $scale ], [ 2, 4 ], defined $disp? 10:6);
}
sub _encode_mathop8_mem_immed {
	my ($self, $opcode8, $opcode_reg, $value, $base_reg, $disp, $index_reg, $scale)= @_;
	use integer;
	(($value >> 8) == ($value >> 9)) or croak "$value is wider than 8 bit";
	$self->_encode_op_reg_mem(0, $opcode8, $opcode_reg, $base_reg, $disp, $index_reg, $scale).pack('C',$value&0xFF);
}

# _append_possible_unknown($encoder, \@encoder_args, $unknown_pos, $estimated_length)
#
# Append an instruction whose arguments may include values that are not known yet.
# $unknown_pos is the index (or an arrayref of indexes) within @encoder_args of each argument
# that is allowed to be such a value: an object with a ->value method, or a reference to a
# variable holding a label, a label name, or undef (which then receives a new label).
#
# If all of them are plain numbers the instruction is encoded immediately.  Otherwise it is
# queued, and encoded once every value can be resolved.  The unknown objects are kept in
# the 'unknown' parameter of the queued item, keyed by argument index.
sub _append_possible_unknown {
	my ($self, $encoder, $encoder_args, $unknown_pos, $estimated_length)= @_;
	my %unknown;
	for my $pos (ref $unknown_pos? @$unknown_pos : $unknown_pos) {
		my $u= $encoder_args->[$pos];
		next unless ref $u && !looks_like_number($u);
		$u= ref $$u? $$u : defined $$u? $self->get_label($$u) : ($$u= $self->get_label)
			if ref $u eq 'SCALAR' || ref $u eq 'REF';
		ref($u)->can('value')
			or croak "Expected object with '->value' method";
		$unknown{$pos}= $u;
	}
	if (%unknown) {
		$self->_mark_unresolved(
			$estimated_length,
			encode => sub {
				my ($self, $params)= @_;
				my @args= @$encoder_args;
				for my $pos (keys %{ $params->{unknown} }) {
					my $u= $params->{unknown}{$pos};
					$args[$pos]= $u->value
						// croak "Value '".($u->can('name')? $u->name : $u)."' is still unresolved";
				}
				$self->$encoder(@args);
			},
			unknown => \%unknown,
		);
	}
	else {
		$self->{_buf} .= $self->$encoder(@$encoder_args);
	}
	$self;
}

#=head2 C<_mark_unresolved($location, encode => sub {...}, %other)>
#
#Creates a new unresolved marker in the instruction stream, indicating things which can't be known
#until the entire instruction stream is written. (such as jump instructions).
#
#The parameters 'offset' and 'len' will be filled in automatically based on the $location parameter.
#If C<$location> is negative, it indicates offset is that many bytes backward from the end of the
#buffer.  If C<$location> is positive, it means the unresolved symbol hasn't been written yet and
#the 'offset' will be the current end of the buffer and 'len' is the value of $location.
#
#The other usual (but not required) parameter is 'encode'.  This references a method callback which
#will return the encoded instruction (or die, if there is still not enough information to do so).
#
#All C<%other> parameters are passed to the callback as a HASHREF.
#
#=cut

sub _mark_unresolved {
	my ($self, $location)= (shift, shift);
	my $offset= length($self->{_buf});
	
	# If location is negative, move the 'offset' back that many bytes.
	# The length is the abs of location.
	if ($location < 0) {
		$location= -$location;
		$offset -= $location;
	}
	# If the location is positive, offset is the end of the string.
	# Add padding bytes for the length of the instruction.
	else {
		$self->{_buf} .= "\0" x $location;
	}
	
	if ($self->{debug}) {
		my ($i, @caller);
		# Walk up stack until the entry-point method
		while (@caller= caller(++$i)) {
			last if $caller[0] ne __PACKAGE__;
		}
		push @_, caller => \@caller;
	}
	#print "Unresolved at $offset ($location)\n";
	push @{ $self->_unresolved }, { offset => $offset, len => $location, @_ };
	$self;
}

sub _repack {
	my ($self, $params)= @_;
	my $obj= $params->{value};
	my $v= $obj->value;
	defined $v or croak "Value '".($obj->can('name')? $obj->name : $obj)."' has not been assigned";
	my $bits= $params->{bits};
	return pack('Q<', $v) if $bits == 64;
	$v= _check_imm($v, $bits, $params->{signed});
	return $bits == 8? pack('C', $v & 0xFF)
		: $bits == 16? pack('v', $v & 0xFFFF)
		: pack('V', $v);
}

#=head2 C<_resovle>
#
#This is the algorithm that resolves the unresolved instructions.  It takes an iterative approach
#that is relatively efficient as long as the predicted lengths of the unresolved instructions are
#correct.  If many instructions guess the wrong length then this could get slow for very long
#instruction strings.
#
#=cut

sub _resolve {
	my $self= shift;
	
	# We repeat the process any time something changed length.  Jumps only ever grow, so
	# this settles quickly; the limit is a safety net so that a length which keeps changing
	# for some other reason is reported instead of looping forever.
	my $max_passes= 16 + 4 * @{ $self->_unresolved };
	my $changed_len= 1;
	while ($changed_len) {
		$changed_len= 0;
		--$max_passes >= 0
			or croak "Instruction lengths did not settle; an instruction keeps changing size";
		
		# Track the amount we have shifted the current instruction in $ofs
		my $ofs= 0;
		for my $p (@{ $self->_unresolved }) {
			#print "# Shifting $p by $ofs\n" if $ofs;
			$p->{offset} += $ofs if $ofs;
			
			# Ignore things without an 'encode' callback (like labels)
			my $fn= $p->{encode}
				or next;
			
			# Get new encoding, then replace those bytes in the instruction string
			eval {
				my $enc= $self->$fn($p);
				substr($self->{_buf}, $p->{offset}, $p->{len})= $enc;
				
				# If the length changed, update $ofs and current ->len
				if (length($enc) != $p->{len}) {
					#print "# New size is ".length($enc)."\n";
					$changed_len= 1;
					$ofs += (length($enc) - $p->{len});
					$p->{len}= length($enc);
				}
				1
			} or do {
				if ($p->{caller}) {
					croak "Failed to encode instruction $p->{caller}[3] from $p->{caller}[1] line $p->{caller}[2]:\n   $@";
				} else {
					croak "Failed to encode instruction (enable diagnostics with ->debug(1) ): $@";
				}
			}
		}
	}
}

1;
