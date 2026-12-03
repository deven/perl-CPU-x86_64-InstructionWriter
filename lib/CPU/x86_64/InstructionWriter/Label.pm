package CPU::x86_64::InstructionWriter::Label;
# VERSION
use strict;
use warnings;
use Carp;
use Scalar::Util 'blessed', 'looks_like_number';
use overload
	'-' => sub { $_[2]? croak("Can't subtract a label from a number") : $_[0]->minus($_[1]) },
	'+' => sub { $_[0]->plus($_[1]) },
	fallback => 1;

# ABSTRACT: Object representing a jump target in the code

=head1 DESCRIPTION

Forward-jumps in X86 can be fairly difficult because the instructions are variable length, and
depending on how far the jump needs to go, the jump instruction itself can be variable-length
which affects the address it jumps to.  The InstructionWriter inserts these objects as place
holders and then resolves their address later.

=head1 ATTRIBUTES

=head2 name

The user-readable name of the label

=head2 relative_to

The constant or placeholder object representing the start address for the assembled unit in
which this label was declared.

=head2 offset

The address of this label, relative to 'relative_to'.

=cut 

sub relative_to { @_ > 1 && carp "Read-only"; $_[0]{relative_to} }
sub name  { @_ > 1 && carp "Read-only"; $_[0]{name} }
sub offset { @_ > 1 && carp "Read-only"; $_[0]{offset} }
sub value {
	my $offset= $_[0]{offset};
	my $rel= !defined $_[0]{relative_to}? 0
		: ref $_[0]{relative_to}? $_[0]{relative_to}->value
		: $_[0]{relative_to};
	defined $offset && defined $rel? $offset + $rel : undef;
}

=head1 METHODS

=head2 minus

  my $distance= $label->minus($other_label);   # or:  $label - $other_label
  my $address=  $label->minus($number);        # or:  $label - $number

Return a L<CPU::x86_64::InstructionWriter::Difference> for the distance from C<$other_label>
to this label, or for the address C<$number> bytes before this label.  The result can be used
as an immediate value or as data, and is evaluated when the instructions are resolved.

=head2 plus

  my $address= $label->plus($number);          # or:  $label + $number

Return a L<CPU::x86_64::InstructionWriter::Difference> for the address C<$number> bytes after
this label.

=cut

sub minus {
	my ($self, $other)= @_;
	require CPU::x86_64::InstructionWriter::Difference;
	return CPU::x86_64::InstructionWriter::Difference->new(label => $self, minus_label => $other)
		if blessed $other && $other->can('offset');
	!ref $other && looks_like_number($other)
		or croak "Can only subtract a number or a label from a label";
	CPU::x86_64::InstructionWriter::Difference->new(label => $self, constant => -$other);
}

sub plus {
	my ($self, $number)= @_;
	require CPU::x86_64::InstructionWriter::Difference;
	!ref $number && looks_like_number($number)
		or croak "Can only add a number to a label";
	CPU::x86_64::InstructionWriter::Difference->new(label => $self, constant => $number);
}

=head1 CONSTRUCTOR

Use L<CPU::x86_64::InstructionWriter/get_label> to create labels.

=cut

1;
