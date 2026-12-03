package CPU::x86_64::InstructionWriter::RipRelative;
# VERSION
use strict;
use warnings;
use Carp;
use CPU::x86_64::InstructionWriter::Difference;
our @ISA= ( 'CPU::x86_64::InstructionWriter::Difference' );

# ABSTRACT: Object representing an offset to a label

=head1 DESCRIPTION

The L<CPU::x86_64::InstructionWriter::Label> object resolves to an absolute address.
A RIP-relative instruction instead needs the distance from the end of the instruction to
the label.  This is a L<CPU::x86_64::InstructionWriter::Difference> where the label that is
subtracted marks the end of the instruction.

=head1 ATTRIBUTES

=head2 rip

A reference to the label marking the end of the RIP-relative instruction.  This is the
C<minus_label> of the Difference.

=head2 label

The label the RIP-relative instruction should point to

=cut

sub new {
	my ($class, %fields)= @_;
	$fields{minus_label}= delete $fields{rip} if exists $fields{rip};
	$class->SUPER::new(%fields);
}

sub rip { @_ > 1 && carp "Read-only"; $_[0]{minus_label} }
sub name  { 'rip-to-' . $_[0]{label}->name }

=head1 CONSTRUCTOR

These are created by the InstructionWriter when a memory location has C<RIP> as its base
register and a label as its displacement.

=cut

1;
