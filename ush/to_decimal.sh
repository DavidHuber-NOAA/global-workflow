#!/bin/bash

# This utility takes any integer with or without leading zeros and outputs the same integer without leading zeros.
# This takes one argument, which is the integer to be processed.
# This treats -0 and +0 as 0, and outputs 0 for those cases.
# Use this utility to normalize integers and avoid using 10# conversions, which are fragile.

to_decimal() {
    if [[ $# -ne 1 || ! $1 =~ ^[+-]?[0-9]+$ ]]; then
        echo 'ERROR: to_decimal expected a decimal integer'
        exit 1
    fi

    local digits=$1
    local sign=
    # Remove the sign from digits and assign a '-' to sign if the number is negative.
    case ${digits} in
        -*) sign=-; digits=${digits#-} ;;
        +*) digits=${digits#+} ;;
    esac

    # Remove leading zeros from digits.
    digits=${digits#"${digits%%[!0]*}"}

    # If digits is empty, then it only contained zeros, so output 0.
    if [[ -z ${digits} ]]; then
        return 0
    else
        # Otherwise, the number is non-zero, so output the sign and digits.
        return "${sign}${digits}"
    fi
}
