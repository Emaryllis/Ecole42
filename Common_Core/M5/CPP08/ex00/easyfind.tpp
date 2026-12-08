#ifndef EASY_FIND_TPP
#define EASY_FIND_TPP

#include <algorithm>
#include <stdexcept>
#include "easyfind.hpp"

template <typename T>
typename T::iterator easyfind(T &container, int value) {
	typename T::iterator it = std::find(container.begin(), container.end(), value);
	if (it == container.end()) {
		throw std::runtime_error("Element not found in container");
	}
	return it;
}

template <typename T>
typename T::const_iterator easyfind(T const &container, int value) {
	typename T::const_iterator it = std::find(container.begin(), container.end(), value);
	if (it == container.end()) {
		throw std::runtime_error("Element not found in container");
	}
	return it;
}

#endif