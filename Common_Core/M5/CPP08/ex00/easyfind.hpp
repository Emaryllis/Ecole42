#ifndef EASY_FIND_HPP
#define EASY_FIND_HPP

template <typename T>
typename T::iterator easyfind(T &container, int value);

template <typename T>
typename T::const_iterator easyfind(T const &container, int value);

#include "easyfind.tpp"

#endif