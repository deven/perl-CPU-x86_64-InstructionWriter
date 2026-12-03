package CPU::x86_64::InstructionWriter::Difference;
# VERSION
use strict;
use warnings;
use Carp;
use Scalar::Util 'blessed', 'looks_like_number';
use overload
	'-' => sub { $_[2]? croak("Can't subtract a label from a number") : $_[0]->minus($_[1]) },
	'+' => sub { $_[0]->plus($_[1]) },
	fallback => 1;

# ABSTRACT: A label, optionally minus another label, plus a constant

=head1 SYNOPSIS

  my $length=  $end_label - $start_label;      # distance between two labels
  my $field=   $struct_label + 8;              # address 8 bytes past a label
  my $entry=   $case_label - $table_label;     # entry of a position-independent jump table
  
  $writer->mov('edx', $length);
  $writer->data_i32($entry);

=head1 DESCRIPTION

This object represents a value calculated from the position of one or two
L<labels|CPU::x86_64::InstructionWriter::Label>: C<< label - minus_label + constant >>.
Like a label, it can be used wherever the InstructionWriter accepts a value that is not known
yet, and is evaluated when the instructions are resolved, so it remains correct when
instructions between the labels change length.

The difference of two labels of the same writer does not depend on where the code is loaded,
so it can be resolved without a C<start_address>.  A label plus a constant is an absolute
address, and needs the C<start_address> like the label itself.

You normally create these with the C<minus> and C<plus> methods of a label, or with the
C<-> and C<+> operators, which call them.

=head1 CONSTRUCTOR

=head2 new

  CPU::x86_64::InstructionWriter::Difference->new(
    label => $label, minus_label => $other_label, constant => $number
  )

Only C<label> is required.

=cut

sub new {
	my ($class, %fields)= @_;
	blessed $fields{label} && $fields{label}->can('offset')
		or croak "'label' must be a label object";
	!defined $fields{minus_label} || (blessed $fields{minus_label} && $fields{minus_label}->can('offset'))
		or croak "'minus_label' must be a label object";
	$fields{constant} //= 0;
	bless \%fields, $class;
}

=head1 ATTRIBUTES

=head2 label

The label whose position is the starting point of the calculation.

=head2 minus_label

The label whose position is subtracted, or C<undef>.

=head2 constant

A number added to the result.  Defaults to 0.

=head2 name

A description of the calculation, for error messages.

=head2 value

The numeric result, or C<undef> if it can't be calculated yet.

=cut

sub label       { @_ > 1 && carp "Read-only"; $_[0]{label} }
sub minus_label { @_ > 1 && carp "Read-only"; $_[0]{minus_label} }
sub constant    { @_ > 1 && carp "Read-only"; $_[0]{constant} }

sub name {
	my $self= shift;
	my $name= $self->{label}->name;
	$name .= ' - ' . $self->{minus_label}->name if defined $self->{minus_label};
	$name .= ($self->{constant} < 0? ' - ' : ' + ') . abs($self->{constant}) if $self->{constant};
	$name;
}

sub value {
	my $self= shift;
	my ($label, $minus)= @{$self}{'label', 'minus_label'};
	my $value;
	if (!defined $minus) {
		$value= $label->value;
	}
	# Labels measured from the same place can be compared without knowing where that is
	elsif (($label->relative_to || 0) == ($minus->relative_to || 0)) {
		my ($ofs, $minus_ofs)= ($label->offset, $minus->offset);
		$value= $ofs - $minus_ofs if defined $ofs && defined $minus_ofs;
	}
	else {
		my ($val, $minus_val)= ($label->value, $minus->value);
		$value= $val - $minus_val if defined $val && defined $minus_val;
	}
	defined $value? $value + $self->{constant} : undef;
}

=head1 METHODS

=head2 plus

  my $new= $difference->plus($number);

Return a new object with C<$number> added to the constant.

=head2 minus

  my $new= $difference->minus($number);
  my $new= $difference->minus($label);

Return a new object with C<$number> subtracted from the constant, or with C<$label> as the
C<minus_label>.  Only one label can be subtracted.

=cut

sub plus {
	my ($self, $number)= @_;
	!ref $number && looks_like_number($number)
		or croak "Can only add a number to a label expression";
	ref($self)->new(%$self, constant => $self->{constant} + $number);
}

sub minus {
	my ($self, $other)= @_;
	if (blessed $other && $other->can('offset')) {
		defined $self->{minus_label}
			and croak "Can't subtract a second label";
		return ref($self)->new(%$self, minus_label => $other);
	}
	!ref $other && looks_like_number($other)
		or croak "Can only subtract a number or a label from a label expression";
	ref($self)->new(%$self, constant => $self->{constant} - $other);
}

1;
